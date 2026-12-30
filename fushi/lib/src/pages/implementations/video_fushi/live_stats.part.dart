part of '../video_fushi_page.dart';

/// The statistics card of a live stream: its toggle, which every layout draws in
/// its own place, and the card over the picture. What the numbers mean is in
/// [VideoLiveStatsTracker].
extension _VideoLiveStats on _VideoFushiPageState {
  /// Whether the stream on screen has a card to show.
  bool get _hasLiveVideoStats => _mediaCapabilities?.isLive == true;

  /// Feeds the tracker from the player's own notifications, which cost nothing,
  /// so that stalls and minutes count from the start and not from the moment the
  /// card is opened.
  void _attachLiveVideoStats(VideoPlayerController controller) {
    if (!_hasLiveVideoStats) {
      _detachLiveVideoStats();
      // This source has no button to put the card away with.
      _liveVideoStatsVisible.value = false;
      return;
    }
    if (_liveVideoStatsController == controller) return;
    _detachLiveVideoStats();
    _liveVideoStatsController = controller;
    controller.addListener(_observeLiveVideoStats);
    controller.positionMsListenable.addListener(_observeLiveVideoStats);
    _observeLiveVideoStats();
  }

  void _detachLiveVideoStats() {
    final VideoPlayerController? controller = _liveVideoStatsController;
    _liveVideoStatsController = null;
    controller?.removeListener(_observeLiveVideoStats);
    controller?.positionMsListenable.removeListener(_observeLiveVideoStats);
  }

  void _feedLiveVideoStats() {
    final VideoPlayerController? controller = _liveVideoStatsController;
    if (controller == null) return;
    final Object? client = _effectiveRemoteClient;
    _liveVideoStatsTracker.observe(
      openedAt: controller.streamOpenedAt,
      startDelay: client is RemoteVideoLiveStreamMetadata
          ? client.liveTimingHint?.startDelay
          : null,
      playing: controller.isPlaying,
      buffering: controller.isBuffering,
      positionMs: controller.positionMs,
      seekGeneration: controller.seekGeneration,
    );
  }

  void _toggleLiveVideoStats() {
    final bool show = !_liveVideoStatsVisible.value;
    if (show) _controller?.requestImmediateMpvStatsSample();
    _liveVideoStatsVisible.value = show;
    _pokeControlsVisible();
  }

  /// The name of the quality in play, as the quality menu gives it.
  String get _liveVideoStatsQuality {
    final RemoteVideoStreamVariants? client = _streamVariantsClient;
    if (client != null) {
      final List<RemoteVideoStreamVariant> variants = client.streamVariants;
      final int index = client.streamVariantIndex;
      if (index >= 0 && index < variants.length) return variants[index].label;
    }
    return _qualityCurrentLabel ?? t.video_quality_auto;
  }

  IconData get _liveVideoStatsIcon =>
      FushiIcons.resolve(FushiIcons.info, filled: _liveVideoStatsVisible.value);

  /// The toggle among the player's own buttons at the top end. Null when there
  /// is nothing to toggle or the surface has no room for buttons.
  Widget? _liveVideoStatsButton({required bool desktop}) {
    if (!_hasLiveVideoStats || _inMiniWindow || _immersiveLocked.value) {
      return null;
    }
    return FushiTooltip(
      message: TwitchText.liveStats,
      child: _chromeIconButton(
        icon: _liveVideoStatsIcon,
        desktop: desktop,
        tone: _liveVideoStatsVisible.value
            ? VideoM3eButtonTone.secondary
            : VideoM3eButtonTone.neutral,
        onPressed: _toggleLiveVideoStats,
      ),
    );
  }

  /// The same toggle in a floating group of its own, as the M3E top bar draws
  /// buttons that come and go.
  Widget? _liveVideoStatsTopBarButton({required bool desktop}) {
    final Widget? button = _liveVideoStatsButton(desktop: desktop);
    if (button == null) return null;
    return Padding(
      key: const ValueKey<String>('video_live_stats_top_bar'),
      padding: EdgeInsetsDirectional.only(end: 8 * _videoUiScale),
      child: VideoControlBar(
        fill: false,
        clusterStyle: _m3eFloatingBarStyle(verticalAlignment: 0),
        moreButtonBuilder: (VoidCallback open) =>
            _videoBarMoreButton(open, desktop: desktop),
        singleActionButtonBuilder: (VideoBarMenuAction action) =>
            _videoBarSingleActionButton(action, desktop: desktop),
        onMenuOpenChanged: _onVideoBarMenuOpenChanged,
        entries: <VideoBarEntry>[VideoBarEntry(child: button)],
      ),
    );
  }

  /// The card, on screen for as long as it is wanted and whether or not the
  /// controls are. The controls are drawn over it.
  Widget _buildLiveVideoStatsOverlay(VideoPlayerController controller) {
    final bool besideCorners = _showsPortraitLiveOverlay(context);
    return Positioned.fill(
      child: ListenableBuilder(
        listenable: Listenable.merge(<Listenable>[
          _liveVideoStatsVisible,
          _miniSurface,
        ]),
        builder: (BuildContext context, Widget? _) {
          final Widget child;
          if (!_liveVideoStatsVisible.value ||
              !_hasLiveVideoStats ||
              _inMiniWindow) {
            child = const SizedBox.shrink();
          } else if (besideCorners) {
            child = _liveVideoStatsCard(
              controller,
              VideoPortraitLiveOverlay.cardMarginFor(
                topActions: _portraitLiveTopActions.length,
                bottomActions: _portraitLiveBottomActions.length,
              ),
            );
          } else {
            child = Padding(
              padding: EdgeInsets.only(top: _videoTopBarMargin().top),
              child: _followTopChrome(
                (BuildContext context, double top) => _liveVideoStatsCard(
                  controller,
                  EdgeInsets.fromLTRB(16, top, 16, 8),
                ),
              ),
            );
          }
          return AnimatedSwitcher(
            duration: fushiMotionDuration(context, FushiMotion.short),
            child: child,
          );
        },
      ),
    );
  }

  /// Listening to [VideoPlayerController.mpvStatsSnapshot] is what makes the
  /// controller ask libmpv, so this is built only while the card is shown.
  Widget _liveVideoStatsCard(
    VideoPlayerController controller,
    EdgeInsetsGeometry margin,
  ) {
    return ValueListenableBuilder<VideoMpvStatsSnapshot?>(
      valueListenable: controller.mpvStatsSnapshot,
      builder:
          (BuildContext context, VideoMpvStatsSnapshot? sample, Widget? _) {
            _observeLiveVideoStats();
            _liveVideoStatsTracker.addSample(sample);
            final Object? client = _effectiveRemoteClient;
            return VideoLiveStatsOverlay(
              key: const ValueKey<String>('video-live-stats'),
              view: _liveVideoStatsTracker.view(
                quality: _liveVideoStatsQuality,
                playlist: client is TwitchVideoClient
                    ? client.livePlaylistRoute
                    : null,
              ),
              margin: margin,
            );
          },
    );
  }
}
