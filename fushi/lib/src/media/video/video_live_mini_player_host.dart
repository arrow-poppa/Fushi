/// The small window of a live stream that plays on without its page.
///
/// [VideoLiveMiniPlayerManager] holds the stream; this draws it above every
/// page of the app and turns what happens to the window into its calls. It is
/// mounted once, in the root of the app, and is empty while nothing plays.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/video/video_apple_chrome.dart';
import 'package:fushi/src/media/video/video_background_media_session.dart';
import 'package:fushi/src/media/video/video_chrome_colors.dart';
import 'package:fushi/src/media/video/video_live_mini_player.dart';
import 'package:fushi/src/media/video/video_player_controller.dart';
import 'package:fushi/src/models/app_model.dart';
import 'package:fushi/src/models/audio_controller.dart';
import 'package:fushi/src/platform/mobile/android_picture_in_picture.dart';
import 'package:fushi/src/platform/sensor_housing_edge.dart';
import 'package:fushi/src/utils/adaptive/adaptive_navigation.dart'
    show kAdaptiveNavBarContentHeight;
import 'package:fushi/src/utils/adaptive/adaptive_platform.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart'
    show adaptiveIndicator;
import 'package:fushi/src/utils/app_ui_scale.dart';
import 'package:fushi/src/utils/components/fading_chrome_gate.dart';
import 'package:fushi/src/utils/components/fushi_design_tokens.dart'
    show FushiBorderRadius;
import 'package:fushi/src/utils/components/fushi_motion_tokens.dart';
import 'package:fushi/src/utils/components/fushi_neutral_decor.dart'
    show kFushiFloatingElevation;
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart'
    show NoVideoControls, SubtitleViewConfiguration, Video;

/// Connects [VideoLiveMiniPlayerOverlay] to the app.
class VideoLiveMiniPlayerHost extends ConsumerWidget {
  const VideoLiveMiniPlayerHost({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppModel appModel = ref.watch(appProvider);
    return VideoLiveMiniPlayerOverlay(
      manager: VideoLiveMiniPlayerManager.instance,
      navigator: () => appModel.navigatorKey.currentState,
      backgroundPlay: () => appModel.videoBackgroundPlay,
      createBackgroundAudio: () {
        final AudioController audio = appModel.audioCtrl;
        return VideoBackgroundMediaSession(
          seat: audio.seat(MediaSessionOwner.video),
          handler: () async {
            await audio.initialiseHandler();
            return audio.audioHandler;
          },
          controls: VideoMediaSessionControls.of(audio),
          fullNotification: () => appModel.showMediaNotification,
        );
      },
    );
  }
}

/// Where the card may be in a window, and which corner it goes to.
@immutable
final class VideoLiveMiniPlayerLayout {
  const VideoLiveMiniPlayerLayout._({required this.bounds, required this.card});

  /// The layout in a [window] whose [safeInsets] are covered by the system, with
  /// a navigation bar [navBarHeight] high above the bottom one. An open keyboard
  /// ([keyboardInset]) pushes the card up instead.
  factory VideoLiveMiniPlayerLayout.of({
    required Size window,
    required EdgeInsets safeInsets,
    required double navBarHeight,
    required double keyboardInset,
  }) {
    final EdgeInsets clear = EdgeInsets.fromLTRB(
      safeInsets.left + _margin,
      safeInsets.top + _margin,
      safeInsets.right + _margin,
      math.max(safeInsets.bottom + navBarHeight, keyboardInset) + _margin,
    );
    final Rect bounds = Rect.fromLTWH(
      clear.left,
      clear.top,
      math.max(0, window.width - clear.horizontal),
      math.max(0, window.height - clear.vertical),
    );
    final double width = math.min(
      _cardWidth,
      math.min(bounds.width, bounds.height * _aspectRatio),
    );
    return VideoLiveMiniPlayerLayout._(
      bounds: bounds,
      card: Size(width, width / _aspectRatio),
    );
  }

  static const double _margin = 12;
  static const double _cardWidth = 180;
  static const double _aspectRatio = 16 / 9;

  /// How far a card that is let go still glides, in seconds of its speed.
  static const double _glideSeconds = 0.12;

  /// What the card stays inside of.
  final Rect bounds;
  final Size card;

  /// The card in [corner], which is one of the four corner [Alignment]s.
  Rect at(Alignment corner) => corner.inscribe(card, bounds);

  /// The card where the finger holds it, at [held], as far as [bounds] allow.
  Rect within(Rect held) {
    // Never negative, which rounding could make it for a card that just fits.
    final double roomX = math.max(0.0, bounds.width - card.width);
    final double roomY = math.max(0.0, bounds.height - card.height);
    return Rect.fromLTWH(
      bounds.left + (held.left - bounds.left).clamp(0.0, roomX),
      bounds.top + (held.top - bounds.top).clamp(0.0, roomY),
      card.width,
      card.height,
    );
  }

  /// The corner a card let go at [from] with [velocity] (per second) ends in.
  Alignment cornerFor(Rect from, Offset velocity) {
    final Offset end = from.center + velocity * _glideSeconds;
    return Alignment(
      end.dx < bounds.center.dx ? -1 : 1,
      end.dy < bounds.center.dy ? -1 : 1,
    );
  }
}

/// The card, its controls and what the app's lifecycle does to the stream.
class VideoLiveMiniPlayerOverlay extends StatefulWidget {
  const VideoLiveMiniPlayerOverlay({
    required this.manager,
    required this.navigator,
    required this.backgroundPlay,
    required this.createBackgroundAudio,
    super.key,
  });

  final VideoLiveMiniPlayerManager manager;

  /// Where the page opens again; null while the app has no navigator.
  final NavigatorState? Function() navigator;

  /// The viewer's setting to go on playing the sound of a video in the
  /// background.
  final bool Function() backgroundPlay;

  /// The system's media controls for that sound.
  final VideoBackgroundMediaSession Function() createBackgroundAudio;

  @override
  State<VideoLiveMiniPlayerOverlay> createState() =>
      _VideoLiveMiniPlayerOverlayState();
}

class _VideoLiveMiniPlayerOverlayState extends State<VideoLiveMiniPlayerOverlay>
    with WidgetsBindingObserver {
  /// How long the controls stay after the last touch.
  static const Duration _controlsLinger = Duration(seconds: 3);
  static const double _targetSize = 48;

  VideoLiveMiniPlayerSession? _session;

  /// What the card shows of the player, which reports far more often than this
  /// changes.
  ({bool playing, bool buffering}) _playback = (
    playing: false,
    buffering: false,
  );

  Alignment _corner = Alignment.bottomRight;

  /// Where the finger holds the card, which can be past the edge the card stops
  /// at; null while it is in its corner.
  Rect? _held;

  /// The window of the last build. Only a move inside one window is animated.
  Size? _window;

  bool _controlsRevealed = false;
  Timer? _controlsTimer;

  StreamSubscription<bool>? _pictureInPictureSub;
  bool _inPictureInPicture = false;

  /// Whether this device has the system's window. Not asked before there is a
  /// stream to show in it.
  bool _pipSupported = false;

  bool _leftForeground = false;
  bool _pausedForBackground = false;
  VideoBackgroundMediaSession? _backgroundAudio;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _inPictureInPicture = AndroidPictureInPicture.isActive;
    _pictureInPictureSub = AndroidPictureInPicture.modeChanges.listen(
      _onPictureInPictureChanged,
    );
    widget.manager.addListener(_onSessionChanged);
    _follow(widget.manager.session);
  }

  @override
  void didUpdateWidget(VideoLiveMiniPlayerOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.manager, widget.manager)) return;
    oldWidget.manager.removeListener(_onSessionChanged);
    widget.manager.addListener(_onSessionChanged);
    _follow(widget.manager.session);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.manager.removeListener(_onSessionChanged);
    unawaited(_pictureInPictureSub?.cancel());
    _follow(null);
    super.dispose();
  }

  void _onSessionChanged() {
    if (!mounted) return;
    setState(() => _follow(widget.manager.session));
  }

  /// Makes [session] the one shown. Whatever this did to the one before ends
  /// here: it has a page again, or is closed.
  void _follow(VideoLiveMiniPlayerSession? session) {
    if (identical(session, _session)) return;
    _session?.controller.removeListener(_onPlayerTick);
    _backgroundAudio?.dispose();
    _backgroundAudio = null;
    _leftForeground = false;
    _pausedForBackground = false;
    _held = null;
    _controlsTimer?.cancel();
    _controlsTimer = null;
    _session = session;
    _controlsRevealed = false;
    if (session == null) return;
    _pipSupported = AndroidPictureInPicture.isKnownSupported;
    if (!_pipSupported) unawaited(_probePictureInPicture());
    session.controller.addListener(_onPlayerTick);
    _playback = _readPlayback(session.controller);
    // Shown once by themselves, so that the way back and out can be seen.
    _revealControls();
  }

  /// The stream can be here before anybody has asked the system: its page was
  /// left too soon for that, or never asked.
  Future<void> _probePictureInPicture() async {
    final bool supported = await AndroidPictureInPicture.isSupported();
    if (!mounted || _session == null || supported == _pipSupported) return;
    setState(() => _pipSupported = supported);
  }

  static ({bool playing, bool buffering}) _readPlayback(
    VideoPlayerController controller,
  ) => (playing: controller.isPlaying, buffering: controller.isBuffering);

  void _onPlayerTick() {
    final VideoLiveMiniPlayerSession? session = _session;
    if (!mounted || session == null) return;
    final ({bool playing, bool buffering}) next = _readPlayback(
      session.controller,
    );
    if (next == _playback) return;
    final bool started = next.playing && !_playback.playing;
    setState(() => _playback = next);
    // A new address that was still being asked for when the app left.
    if (started &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused) {
      _enterBackground();
    }
  }

  // ── Lifecycle ─────────────────────────────────────────────────────────────

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_session == null) return;
    switch (state) {
      case AppLifecycleState.hidden:
        _leftForeground = true;
      case AppLifecycleState.paused:
        _leftForeground = true;
        _enterBackground();
      case AppLifecycleState.resumed:
        _leaveBackground();
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  void _onPictureInPictureChanged(bool active) {
    if (!mounted || _inPictureInPicture == active) return;
    setState(() {
      _inPictureInPicture = active;
      _held = null;
    });
    // Closing the system's window stops the activity first, while the window
    // still counts as open, and only then reports that it is gone.
    if (!active &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused) {
      _enterBackground();
    }
  }

  /// Nobody sees the picture any more. The sound goes on if the viewer wants
  /// that, as on the page; otherwise the stream pauses until the app is back.
  void _enterBackground() {
    final VideoLiveMiniPlayerSession? session = _session;
    if (session == null || AndroidPictureInPicture.isActive) return;
    final VideoPlayerController controller = session.controller;
    if (!controller.isPlaying) return;
    if (!widget.backgroundPlay()) {
      _pausedForBackground = true;
      unawaited(controller.pause());
      return;
    }
    unawaited(controller.suspendVideoForBackground());
    final VideoBackgroundMediaSession audio = _backgroundAudio ??= widget
        .createBackgroundAudio();
    if (audio.engaged) return;
    unawaited(
      audio.engage(
        VideoControllerMediaSessionTarget(
          controller,
          skipSeekSeconds: () => kVideoMediaSessionSeekStepMs ~/ 1000,
        ),
        () => VideoMediaSessionInfo(title: session.title),
      ),
    );
  }

  /// In the order of the page: the picture first, then its decoder, which the
  /// system may have taken away, then playback.
  void _leaveBackground() {
    unawaited(_backgroundAudio?.release());
    final bool leftForeground = _leftForeground;
    final bool pausedForBackground = _pausedForBackground;
    _leftForeground = false;
    _pausedForBackground = false;
    final VideoPlayerController? controller = _session?.controller;
    if (controller == null) return;
    unawaited(controller.resumeVideoAfterBackground());
    final int? durationMs = controller.durationMs;
    if (VideoPlayerController.shouldRefreshDecodeOnResume(
      enteredRealBackground: leftForeground,
      hasVideo: controller.hasFirstFrame,
      seekable: durationMs != null && durationMs > 0,
    )) {
      unawaited(controller.refreshDecodeAfterResume());
    }
    if (pausedForBackground) unawaited(controller.resumePlayback());
  }

  // ── Controls ──────────────────────────────────────────────────────────────

  void _revealControls() {
    _controlsRevealed = true;
    _controlsTimer?.cancel();
    _controlsTimer = Timer(_controlsLinger, () {
      _controlsTimer = null;
      if (mounted) setState(() => _controlsRevealed = false);
    });
  }

  void _toggleControls() {
    setState(() {
      if (_controlsRevealed) {
        _controlsTimer?.cancel();
        _controlsTimer = null;
        _controlsRevealed = false;
      } else {
        _revealControls();
      }
    });
  }

  void _expand() {
    final NavigatorState? navigator = widget.navigator();
    if (navigator != null) widget.manager.expand(navigator);
  }

  void _togglePlayback() {
    setState(_revealControls);
    widget.manager.togglePlayback();
  }

  // ── Card ──────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final VideoLiveMiniPlayerSession? session = _session;
    if (session == null) {
      _window = null;
      return const SizedBox.shrink();
    }
    final double navBarHeight =
        kAdaptiveNavBarContentHeight * FushiAppUiScale.of(context);
    return Positioned.fill(
      // The size of the card is that of the window, not of the scaled pages.
      child: FushiAppUiScaleNeutralizer(
        // Above the navigator there is no overlay for the tooltips. Only the
        // card takes touches: everything else goes to the page underneath.
        child: Overlay.wrap(
          child: ValueListenableBuilder<AxisDirection?>(
            valueListenable: sensorHousingEdge,
            builder: (BuildContext context, AxisDirection? edge, Widget? _) =>
                _buildWindow(context, session, navBarHeight, edge),
          ),
        ),
      ),
    );
  }

  Widget _buildWindow(
    BuildContext context,
    VideoLiveMiniPlayerSession session,
    double navBarHeight,
    AxisDirection? sensorEdge,
  ) {
    final Size window = MediaQuery.sizeOf(context);
    final VideoLiveMiniPlayerLayout layout = VideoLiveMiniPlayerLayout.of(
      window: window,
      safeInsets: obstructedSafeInsets(
        MediaQuery.viewPaddingOf(context),
        sensorEdge,
      ),
      navBarHeight: navBarHeight,
      keyboardInset: MediaQuery.viewInsetsOf(context).bottom,
    );
    final bool fullBleed = _inPictureInPicture;
    final Rect? held = _held;
    final Rect card = fullBleed
        ? Offset.zero & window
        : held != null
        ? layout.within(held)
        : layout.at(_corner);
    final bool glides = !fullBleed && held == null && _window == window;
    _window = window;
    return Stack(
      children: <Widget>[
        AnimatedPositioned.fromRect(
          key: ObjectKey(session),
          rect: card,
          duration: glides
              ? fushiMotionDuration(context, FushiMotion.medium)
              : Duration.zero,
          curve: FushiMotion.release,
          child: TweenAnimationBuilder<double>(
            tween: Tween<double>(begin: 0.8, end: 1),
            duration: fushiMotionDuration(context, FushiMotion.medium),
            curve: FushiMotion.release,
            builder: (BuildContext context, double scale, Widget? child) =>
                Transform.scale(scale: scale, child: child),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              // A screen reader has the controls, which then never hide.
              excludeFromSemantics: true,
              onTap: fullBleed ? null : _toggleControls,
              onPanStart: fullBleed
                  ? null
                  : (_) => setState(() => _held = card),
              onPanUpdate: fullBleed
                  ? null
                  : (DragUpdateDetails details) => setState(
                      () => _held = (_held ?? card).shift(details.delta),
                    ),
              onPanEnd: fullBleed
                  ? null
                  : (DragEndDetails details) => setState(() {
                      _corner = layout.cornerFor(
                        layout.within(_held ?? card),
                        details.velocity.pixelsPerSecond,
                      );
                      _held = null;
                    }),
              onPanCancel: fullBleed
                  ? null
                  : () => setState(() => _held = null),
              child: Semantics(
                container: true,
                label: session.title,
                child: RepaintBoundary(
                  child: PhysicalModel(
                    color: Colors.black,
                    clipBehavior: Clip.antiAlias,
                    borderRadius: fullBleed
                        ? BorderRadius.zero
                        : FushiBorderRadius.card,
                    elevation: fullBleed || isEinkTheme(context)
                        ? 0
                        : kFushiFloatingElevation,
                    child: _buildContent(context, session),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildContent(
    BuildContext context,
    VideoLiveMiniPlayerSession session,
  ) {
    final VideoPlayerController controller = session.controller;
    final bool controlsVisible =
        !_inPictureInPicture &&
        (_controlsRevealed ||
            !_playback.playing ||
            session.failed ||
            MediaQuery.accessibleNavigationOf(context));
    final bool waiting =
        session.renewing || (_playback.buffering && !controlsVisible);
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        if (controller.videoController case final videoController?)
          Video(
            controller: videoController,
            controls: NoVideoControls,
            fill: Colors.black,
            pauseUponEnteringBackgroundMode: false,
            subtitleViewConfiguration: const SubtitleViewConfiguration(
              visible: false,
            ),
          ),
        AndroidPictureInPicturePlaybackSync(
          playback: controller,
          isPlaying: () => controller.isPlaying,
          aspectRatio: () {
            final int width = controller.videoWidth ?? 0;
            final int height = controller.videoHeight ?? 0;
            return width > 0 && height > 0 ? width / height : null;
          },
          playPauseLabel: t.video_bottom_play_pause,
          onPlayPause: widget.manager.togglePlayback,
          autoEnter: (_) => shouldAutoEnterAndroidPiP(
            supported: _pipSupported,
            webMode: false,
            playing: controller.isPlaying,
            backgroundPlay: widget.backgroundPlay(),
            ownsPlayback: true,
          ),
        ),
        FadingChromeGate(
          visible: controlsVisible,
          duration: fushiMotionDuration(context, FushiMotion.short),
          curve: FushiMotion.standard,
          child: _buildControls(context, session),
        ),
        if (waiting)
          IgnorePointer(
            child: Center(
              child: SizedBox.square(
                dimension: 24,
                child: adaptiveIndicator(
                  context: context,
                  color: videoChromeNeutralForeground,
                  strokeWidth: 2.5,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildControls(
    BuildContext context,
    VideoLiveMiniPlayerSession session,
  ) => Stack(
    fit: StackFit.expand,
    children: <Widget>[
      // Keeps white glyphs readable over a bright picture.
      const IgnorePointer(child: ColoredBox(color: Color(0x66000000))),
      PositionedDirectional(
        top: 0,
        start: 0,
        child: _button(
          context,
          name: 'expand',
          icon: FushiIcons.fullscreen,
          tooltip: t.collection_expand,
          onPressed: _expand,
        ),
      ),
      PositionedDirectional(
        top: 0,
        end: 0,
        child: _button(
          context,
          name: 'close',
          icon: FushiIcons.close,
          tooltip: t.dialog_close,
          onPressed: widget.manager.close,
        ),
      ),
      if (!session.renewing)
        Center(
          child: _button(
            context,
            name: 'play',
            icon: session.failed
                ? FushiIcons.refresh
                : _playback.playing
                ? FushiIcons.pause
                : FushiIcons.play,
            tooltip: session.failed ? t.retry : t.video_bottom_play_pause,
            onPressed: _togglePlayback,
          ),
        ),
    ],
  );

  Widget _button(
    BuildContext context, {
    required String name,
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    final Key key = ValueKey<String>('video-live-mini-player-$name');
    if (videoAppleChrome(context)) {
      return VideoGlassCircleButton(
        key: key,
        icon: icon,
        tooltip: tooltip,
        onPressed: onPressed,
        size: _targetSize,
      );
    }
    return FushiIconButtonControl(
      key: key,
      icon: FushiIcon(icon),
      tooltip: tooltip,
      onPressed: onPressed,
      color: videoChromeNeutralForeground,
      constraints: const BoxConstraints(
        minWidth: _targetSize,
        minHeight: _targetSize,
      ),
    );
  }
}
