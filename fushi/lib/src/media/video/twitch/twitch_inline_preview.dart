/// The single-owner inline playback behind the Live tab's card previews and the
/// Clips pager, and the category chips both tabs share.
///
/// Invariants:
/// * One [TwitchInlinePreviewHost] per feed. However many cards or clips the
///   feed shows, at most one native player exists, so scrolling cannot pile up
///   libmpv instances.
/// * Nothing is shown before the engine reports its first rendered frame, and
///   a failure at any point falls back to the thumbnail (for a clip, to the
///   official embed). A dead stream never leaves a black frame.
/// * Pausing (another tab, a route on top, the app in the background) releases
///   the native player at once. So does a live stream in the mini-player: the
///   app decodes one video at a time.
/// * The host never notifies during a build and never after it is disposed:
///   listeners hear about a change in a microtask.
/// * Tests substitute [TwitchPreviewEngine], so no widget test loads libmpv.
library;

import 'dart:async';

import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/media/video/video_live_mini_player.dart';
import 'package:fushi/src/media/video/video_mpv_config.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart' show Media, Player, PlaylistMode;
import 'package:media_kit_video/media_kit_video.dart'
    show
        NoVideoControls,
        SubtitleViewConfiguration,
        Video,
        VideoController,
        VideoControllerConfiguration;

/// Resolves a playable source (through the active proxy chain, or a clip file)
/// for [key] (a channel name or a clip id), or null when there is none.
typedef TwitchInlineSourceResolver =
    Future<ResolvedPlaybackSource?> Function(String key);

/// How long an engine may take to show its first frame before the session is
/// given up.
const Duration kTwitchPreviewStartTimeout = Duration(seconds: 10);

/// One native playback of a preview or a clip.
abstract interface class TwitchPreviewEngine {
  /// Plays [uri] and completes once the first video frame is on screen. Throws
  /// when playback fails or does not start within
  /// [kTwitchPreviewStartTimeout].
  Future<void> start(
    String uri,
    Map<String, String> headers, {
    required bool muted,
    required bool loop,
  });

  Future<void> setMuted(bool muted);

  /// Errors the player reports after [start] completed (a dropped stream).
  Stream<Object> get failures;

  /// The video surface. Valid once [start] has completed.
  Widget buildVideo(BuildContext context, BoxFit fit);

  Future<void> dispose();
}

/// The libmpv engine: one `media_kit` player silenced by its volume (so the
/// sound can be switched on), decoding through the platform's safe hardware
/// path.
final class TwitchMediaKitPreviewEngine implements TwitchPreviewEngine {
  TwitchMediaKitPreviewEngine() {
    _video = VideoController(
      _player,
      configuration: VideoControllerConfiguration(
        hwdec: resolvePlatformHwdec('auto-safe'),
      ),
    );
  }

  final Player _player = Player();
  late final VideoController _video;

  @override
  Future<void> start(
    String uri,
    Map<String, String> headers, {
    required bool muted,
    required bool loop,
  }) async {
    final Completer<void> failed = Completer<void>();
    final StreamSubscription<String> errors = _player.stream.error.listen((
      String _,
    ) {
      if (!failed.isCompleted) failed.complete();
    });
    try {
      await _player.setVolume(muted ? 0 : 100);
      if (loop) await _player.setPlaylistMode(PlaylistMode.single);
      await _player.open(Media(uri, httpHeaders: headers), play: true);
      final bool rendered = await Future.any<bool>(<Future<bool>>[
        _video.waitUntilFirstFrameRendered.then((_) => true),
        failed.future.then((_) => false),
      ]).timeout(kTwitchPreviewStartTimeout);
      if (!rendered) throw StateError('playback failed');
    } finally {
      await errors.cancel();
    }
  }

  @override
  Future<void> setMuted(bool muted) => _player.setVolume(muted ? 0 : 100);

  @override
  Stream<Object> get failures => _player.stream.error;

  @override
  Widget buildVideo(BuildContext context, BoxFit fit) => Video(
    controller: _video,
    controls: NoVideoControls,
    fit: fit,
    fill: Colors.black,
    wakelock: false,
    pauseUponEnteringBackgroundMode: false,
    subtitleViewConfiguration: const SubtitleViewConfiguration(visible: false),
  );

  @override
  Future<void> dispose() => _player.dispose();
}

/// Where a session of a [TwitchInlinePreviewHost] stands.
enum TwitchPreviewPhase { idle, starting, playing, failed }

/// Owns the ONE inline playback of a feed: which key (a channel or a clip) is
/// wanted, whether the feed may play at all, the muted state, and the engine.
///
/// The feed says what it wants with [show] and whether it may play with
/// [setPaused]; the host does the rest: it lets the feed settle on a card
/// before resolving anything ([settle]), resolves, starts the engine, and
/// reports [TwitchPreviewPhase] per key. A failed key is not retried until the
/// feed asks for another key and comes back.
class TwitchInlinePreviewHost extends ChangeNotifier {
  TwitchInlinePreviewHost({
    required TwitchInlineSourceResolver? resolveSource,
    this.pickUri = pickTwitchInlinePreviewUri,
    TwitchPreviewEngineFactory? engineFactory,
    this.settle = const Duration(milliseconds: 320),
    this.loop = false,
    this.fit = BoxFit.cover,
    VideoLiveMiniPlayerManager? miniPlayer,
  }) : _resolveSource = resolveSource,
       _engineFactory = engineFactory ?? TwitchMediaKitPreviewEngine.new,
       _miniPlayer = miniPlayer ?? VideoLiveMiniPlayerManager.instance {
    _miniPlayer.addListener(_onMiniPlayerChanged);
    _suppressed = _miniPlayer.isActive;
  }

  TwitchInlineSourceResolver? _resolveSource;

  /// Null means nothing can play natively (the feed falls back at once).
  TwitchInlineSourceResolver? get resolveSource => _resolveSource;

  /// Follows the feed, whose video source can change while it is shown. What
  /// was resolved, or failed, with the previous resolver is dropped.
  set resolveSource(TwitchInlineSourceResolver? next) {
    if (_resolveSource == next) return;
    _resolveSource = next;
    _release();
    _session = null;
    _phase = TwitchPreviewPhase.idle;
    _reconcile();
    _changed();
  }

  /// Picks the URL to play out of a resolved source.
  final String Function(ResolvedPlaybackSource source) pickUri;
  final TwitchPreviewEngineFactory _engineFactory;

  /// How long a key must stay wanted before anything is resolved.
  final Duration settle;
  final bool loop;
  final BoxFit fit;
  final VideoLiveMiniPlayerManager _miniPlayer;

  String? _wanted;
  String? _session;
  TwitchPreviewPhase _phase = TwitchPreviewPhase.idle;
  bool _paused = false;
  bool _suppressed = false;
  bool _muted = true;
  bool _disposed = false;
  bool _notifyQueued = false;
  int _generation = 0;
  TwitchPreviewEngine? _engine;
  StreamSubscription<Object>? _failures;
  Timer? _settleTimer;
  Completer<void>? _settling;

  /// Whether this host can play anything natively at all.
  bool get canPlay => resolveSource != null;
  bool get muted => _muted;

  /// Whether nothing plays here, in no player at all, because a live stream
  /// plays in the mini-player.
  bool get suppressed => _suppressed;

  TwitchPreviewPhase phaseOf(String key) =>
      key == _session ? _phase : TwitchPreviewPhase.idle;

  bool isPlaying(String key) => phaseOf(key) == TwitchPreviewPhase.playing;

  /// The video surface of the playing session.
  Widget buildVideo(BuildContext context) =>
      _engine?.buildVideo(context, fit) ?? const SizedBox.shrink();

  /// The key the feed wants to play, or null for none.
  void show(String? key) {
    if (_wanted == key) return;
    _wanted = key;
    _reconcile();
  }

  /// A feed that is not on screen plays nothing and holds no native player.
  void setPaused(bool paused) {
    if (_paused == paused) return;
    _paused = paused;
    _reconcile();
  }

  void _onMiniPlayerChanged() {
    if (_disposed || _suppressed == _miniPlayer.isActive) return;
    _suppressed = _miniPlayer.isActive;
    _reconcile();
    _changed();
  }

  void setMuted(bool muted) {
    if (_muted == muted) return;
    _muted = muted;
    final TwitchPreviewEngine? engine = _engine;
    if (engine != null) {
      unawaited(engine.setMuted(muted).catchError((Object _) {}));
    }
    _changed();
  }

  void _reconcile() {
    if (_disposed) return;
    final String? target = _paused || _suppressed || !canPlay ? null : _wanted;
    if (target == _session) return;
    _release();
    _session = target;
    _phase = target == null
        ? TwitchPreviewPhase.idle
        : TwitchPreviewPhase.starting;
    if (target != null) unawaited(_run(target, _generation));
    _changed();
  }

  Future<void> _run(String key, int generation) async {
    bool current() => !_disposed && generation == _generation;
    if (settle > Duration.zero) {
      // A timer the session can cancel: a feed that scrolls on, or is
      // disposed, leaves nothing pending.
      final Completer<void> elapsed = Completer<void>();
      _settling = elapsed;
      _settleTimer = Timer(settle, () {
        if (!elapsed.isCompleted) elapsed.complete();
      });
      await elapsed.future;
      if (!current()) return;
    }
    ResolvedPlaybackSource? source;
    try {
      source = await resolveSource!(key);
    } on Object {
      source = null;
    }
    if (!current()) return;
    final String? uri = source == null ? null : pickUri(source);
    if (source == null || uri == null || !uri.startsWith('https://')) {
      _fail(generation);
      return;
    }
    final TwitchPreviewEngine engine = _engineFactory();
    _engine = engine;
    try {
      await engine.start(uri, source.headers, muted: _muted, loop: loop);
    } on Object {
      _fail(generation);
      return;
    }
    if (!current()) return;
    _failures = engine.failures.listen((Object _) => _fail(generation));
    _phase = TwitchPreviewPhase.playing;
    // A mute toggled while the engine was starting.
    unawaited(engine.setMuted(_muted).catchError((Object _) {}));
    _changed();
  }

  void _fail(int generation) {
    if (_disposed || generation != _generation) return;
    _release();
    _phase = TwitchPreviewPhase.failed;
    _changed();
  }

  /// Ends the running session: the generation moves on (every pending step of
  /// the session turns stale) and the engine is disposed. Touches no state a
  /// listener reads, so it is safe from [dispose].
  void _release() {
    _generation++;
    _settleTimer?.cancel();
    _settleTimer = null;
    final Completer<void>? settling = _settling;
    _settling = null;
    if (settling != null && !settling.isCompleted) settling.complete();
    final TwitchPreviewEngine? engine = _engine;
    _engine = null;
    unawaited(_failures?.cancel());
    _failures = null;
    if (engine != null) unawaited(_disposeEngine(engine));
  }

  Future<void> _disposeEngine(TwitchPreviewEngine engine) async {
    try {
      await engine.dispose();
    } on Object {
      // The player is gone either way.
    }
  }

  void _changed() {
    if (_disposed || _notifyQueued) return;
    _notifyQueued = true;
    scheduleMicrotask(() {
      _notifyQueued = false;
      if (!_disposed) notifyListeners();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _miniPlayer.removeListener(_onMiniPlayerChanged);
    _release();
    super.dispose();
  }
}

/// Creates an engine for one playback session of a [TwitchInlinePreviewHost].
typedef TwitchPreviewEngineFactory = TwitchPreviewEngine Function();

/// A feed card's 16:9 media: the [thumbnail], covered by the host's video once
/// this channel plays and has shown its first frame.
class TwitchInlineLivePreview extends StatelessWidget {
  const TwitchInlineLivePreview({
    super.key,
    required this.host,
    required this.channel,
    required this.thumbnail,
  });

  final TwitchInlinePreviewHost host;
  final String channel;
  final Widget thumbnail;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (BuildContext context, Widget? _) => Stack(
      fit: StackFit.expand,
      children: <Widget>[
        thumbnail,
        if (host.isPlaying(channel)) host.buildVideo(context),
      ],
    ),
  );
}

/// Picks a lightweight non-audio-only HLS variant for inline live previews
/// (preferring <= 480p to save bandwidth and decode cost on mobile).
String pickTwitchInlinePreviewUri(ResolvedPlaybackSource source) {
  final List<QualityVariant> videoVariants = source.qualityVariants
      .where((QualityVariant v) => !v.audioOnly && v.uri.startsWith('https://'))
      .toList();
  if (videoVariants.isEmpty) return source.sourceUri;
  final List<QualityVariant> lowOrMid = videoVariants
      .where((QualityVariant v) => v.height != null && v.height! <= 480)
      .toList();
  if (lowOrMid.isNotEmpty) {
    lowOrMid.sort(
      (QualityVariant a, QualityVariant b) =>
          (b.height ?? 0).compareTo(a.height ?? 0),
    );
    return lowOrMid.first.uri;
  }
  return videoVariants.last.uri;
}

/// A clip is one file: play it as resolved.
String pickTwitchClipUri(ResolvedPlaybackSource source) => source.sourceUri;

/// Horizontal category filter chip strip styled after the official Twitch app
/// (`All` selected as a high-contrast white pill, followed by top categories).
class TwitchCategoryChipStrip extends StatelessWidget {
  const TwitchCategoryChipStrip({
    super.key,
    required this.categories,
    required this.selectedCategoryId,
    required this.onSelected,
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    this.overVideo = false,
  });

  final List<TwitchCategory> categories;

  /// Null means "All".
  final String? selectedCategoryId;
  final ValueChanged<TwitchCategory?> onSelected;
  final EdgeInsets padding;

  /// True when floating over a full-bleed video backdrop (the Clips pager):
  /// always the dark palette, whatever the app theme is.
  final bool overVideo;

  @override
  Widget build(BuildContext context) {
    final TwitchPalette palette = overVideo
        ? TwitchPalette.dark
        : TwitchPalette.of(context);
    final ThemeData theme = Theme.of(context);
    final bool dark = palette.brightness == Brightness.dark;
    final Color activeBg = dark ? Colors.white : const Color(0xFF0E0E10);
    final Color activeFg = dark ? const Color(0xFF0E0E10) : Colors.white;
    final Color idleBg = overVideo
        ? const Color(0x9926262C)
        : palette.surfaceButton;

    Widget pill({
      required Key key,
      required String label,
      required bool selected,
      required VoidCallback onTap,
    }) {
      return Padding(
        padding: const EdgeInsets.only(right: 8),
        child: Semantics(
          selected: selected,
          button: true,
          label: label,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: selected ? activeBg : idleBg,
              borderRadius: const BorderRadius.all(Radius.circular(999)),
            ),
            child: FushiPlainButton(
              key: key,
              onPressed: onTap,
              borderRadius: const BorderRadius.all(Radius.circular(999)),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 7,
                ),
                child: Text(
                  label,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: selected ? activeFg : palette.textPrimary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return SingleChildScrollView(
      key: const ValueKey<String>('twitch-category-chip-strip'),
      scrollDirection: Axis.horizontal,
      padding: padding,
      child: Row(
        children: <Widget>[
          pill(
            key: const ValueKey<String>('twitch-category-chip-all'),
            label: TwitchText.categoryAll,
            selected: selectedCategoryId == null,
            onTap: () => onSelected(null),
          ),
          for (final TwitchCategory category in categories)
            pill(
              key: ValueKey<String>('twitch-category-chip-${category.id}'),
              label: category.name,
              selected: selectedCategoryId == category.id,
              onTap: () => onSelected(category),
            ),
        ],
      ),
    );
  }
}
