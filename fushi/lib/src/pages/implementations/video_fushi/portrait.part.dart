part of '../video_fushi_page.dart';

/// 竖屏播放（拍板台 P9AS-fvjJh）：方向策略、竖屏学习版式、竖屏查词卡。
///
/// 判据都在纯 Dart 的 `video_orientation_policy.dart`（可单测），版式几何在
/// `video_portrait_layout.dart`；这里只做页面接线：
///   * 方向：进入时按设置（横屏 / 按视频比例 / 跟随旋转），控件栏转屏按钮（移动端
///     复用「全屏」槽位）随时切换，可按作品记住。方向集唯一出口是主壳的
///     [_VideoFushiPageState._applyVideoOrientationLock]。
///   * 版式：手机竖屏看横版视频 = 视频贴顶 + 当前句 + 页签（字幕 / 选集 / 章节）+ 底部
///     纯图标浮动工具栏；平板竖屏左右分栏；竖版视频铺满（普通播放布局，右侧竖排按钮）。
///   * 查词：竖屏一律从底部升起半屏卡，拖动条可拉到视频下沿，视频暂停但始终看得见。
extension _VideoPortrait on _VideoFushiPageState {
  /// 「记住每部作品的方向」恢复出来的方向；开关关着 / 没记过时 null。
  VideoOrientationLock? get _rememberedOrientation {
    if (!appModel.videoRememberOrientation) return null;
    return VideoOrientationLock.fromRemembered(
      appModel.videoOrientationForWork(_activeBookUid),
    );
  }

  /// 视频尺寸出来 / 变了（换集、换源）时记下宽高比：竖屏版式据此判断竖版视频，
  /// 「按视频比例」进入方向据此决定横竖。只在比例真变时重建。
  void _syncVideoAspectRatio(VideoPlayerController controller) {
    if (!mounted) return;
    final double? aspect = videoAspectRatioOf(
      controller.videoWidth,
      controller.videoHeight,
    );
    if (aspect == null || aspect == _videoAspectRatio) return;
    final VideoOrientationLock before = _videoOrientationLock;
    _rebuild(() => _videoAspectRatio = aspect);
    if (_videoOrientationLock != before) {
      unawaited(_applyVideoOrientationLock());
    }
  }

  /// 偏好仓库通知：只在「竖屏时显示字幕列表」真变了时重建（仓库任何键变都会通知）。
  void _handlePortraitPrefsChanged() {
    if (!mounted) return;
    final bool value = appModel.videoPortraitSubtitleList;
    if (value == _portraitSubtitleListPref) return;
    _rebuild(() => _portraitSubtitleListPref = value);
  }

  /// 屏幕此刻是不是竖的（看实际窗口尺寸，不看锁）。
  bool _screenIsPortrait(BuildContext context) {
    final Size size = MediaQuery.sizeOf(context);
    return size.height > size.width;
  }

  /// 控件栏转屏按钮（移动端复用「全屏」槽位）：转到另一边并锁住；开着「记住每部作品的
  /// 方向」时落库。
  void _toggleVideoScreenOrientation() {
    if (!isMobilePlatform) return;
    _landscapeFromLiveOverlay = false;
    final VideoOrientationLock target = videoOrientationToggleTarget(
      screenIsPortrait: _screenIsPortrait(context),
    );
    _orientationOverride = target;
    if (appModel.videoRememberOrientation) {
      unawaited(
        appModel.setVideoOrientationForWork(
          _activeBookUid,
          target.storageValue,
        ),
      );
    }
    _pokeControlsVisible();
    unawaited(_applyVideoOrientationLock());
  }

  /// 此刻用哪种竖屏版式（[VideoPortraitLayoutKind.none] = 普通播放布局）。
  VideoPortraitLayoutKind _portraitLayoutKind(BuildContext context) {
    return resolveVideoPortraitLayout(
      mobile: isMobilePlatform,
      screen: MediaQuery.sizeOf(context),
      videoAspectRatio: _videoAspectRatio,
      showSubtitleList: _portraitSubtitleListPref,
      miniSurface: _miniSurface.value != VideoMiniSurface.none,
      liveChatOnly: _portraitLiveChatOnlyNow,
    );
  }

  /// Whether the portrait layout is the video and the live chat alone, as of
  /// now. [_VideoFushiPageState._portraitLiveChatOnly] is what was last built.
  bool get _portraitLiveChatOnlyNow {
    final String? subtitle = _currentSubtitleSource;
    return videoPortraitShowsLiveChatOnly(
      hasRealtimeChat: _liveChat?.realtime == true,
      hasSubtitleCues: _controller?.cues.isNotEmpty ?? false,
      subtitleSelected: subtitle != null && !SubtitleSource.isOff(subtitle),
    );
  }

  /// Subtitles can arrive while the page stands still (loaded or generated), so
  /// the player's notifications are what bring the study layout back.
  void _syncPortraitLiveChatOnly(VideoPlayerController controller) {
    if (!mounted || _controller != controller) return;
    if (_portraitLiveChatOnlyNow == _portraitLiveChatOnly) return;
    _rebuild(() {});
  }

  /// Whether the layout on screen is the live one, video and chat with nothing
  /// to study from. It has no side rails: their buttons act on subtitles. The
  /// saved control layout is left alone.
  bool _isPortraitLiveLayout(BuildContext context) =>
      _portraitLiveChatOnlyNow &&
      _portraitLayoutKind(context) != VideoPortraitLayoutKind.none;

  /// Whether the live layout draws its own controls on the video strip, which
  /// it does where the player has no bars.
  bool _showsPortraitLiveOverlay(BuildContext context) =>
      _liveChat != null &&
      videoPortraitShowsLiveOverlay(
        kind: _portraitLayoutKind(context),
        liveChatOnly: _portraitLiveChatOnlyNow,
        playerDrawsBars: !_controlsDensity.showCenterTransport,
      );

  /// The buttons of the live layout at the top end of the strip.
  List<VideoPortraitLiveAction> get _portraitLiveTopActions =>
      <VideoPortraitLiveAction>[
        if (_hasQualityMenu)
          (
            key: const ValueKey<String>('video-portrait-live-quality'),
            icon: FushiIcons.highQuality,
            tooltip: t.video_quality,
            onPressed: _showQualityMenu,
          ),
        (
          key: const ValueKey<String>('video-portrait-live-settings'),
          icon: _videoControlButtonIcon(VideoControlButton.settings),
          tooltip: _videoControlButtonTooltip(VideoControlButton.settings),
          onPressed: _showPlayerSettings,
        ),
      ];

  /// The buttons of the live layout beside rotation, at the bottom end.
  List<VideoPortraitLiveAction> get _portraitLiveBottomActions =>
      <VideoPortraitLiveAction>[
        if (_miniWindowAvailable)
          (
            key: const ValueKey<String>('video-portrait-live-pip'),
            icon: FushiIcons.pictureInPicture,
            tooltip: t.shortcut_action_video_toggle_mini_window,
            onPressed: () => unawaited(_toggleVideoMiniWindow()),
          ),
        if (_hasLiveVideoStats)
          (
            key: const ValueKey<String>('video-portrait-live-stats'),
            icon: _liveVideoStatsIcon,
            tooltip: TwitchText.liveStats,
            onPressed: _toggleLiveVideoStats,
          ),
      ];

  /// The live layout's own controls on the video strip, shown and hidden with
  /// the player's controls like the centre play button beside them.
  Widget _buildPortraitLiveOverlay(VideoPlayerController controller) {
    final VideoControlsDensitySpec density = _controlsDensity;
    final VideoLiveChatController? chat = _liveChat;
    if (chat == null || !_showsPortraitLiveOverlay(context)) {
      return const SizedBox.shrink();
    }
    final int? viewers = chat.viewerCount;
    final Widget status = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const TwitchLiveBadge(),
        if (viewers != null) ...<Widget>[
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              TwitchText.viewers(twitchFormatCompactCount(context, viewers)),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: videoChromeNeutralForeground,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ],
    );
    return Positioned.fill(
      child: ValueListenableBuilder<bool>(
        valueListenable: _videoControlsVisible,
        builder: (BuildContext context, bool controlsVisible, Widget? child) =>
            FadingChromeGate(
              visible: videoMiniChromeVisible(
                spec: density,
                surface: _miniWindowSurface,
                revealed: _miniChromeRevealed.value,
                controlsVisible: controlsVisible,
              ),
              duration: _videoControlsTransitionDuration,
              child: child!,
            ),
        child: ValueListenableBuilder<bool>(
          valueListenable: _liveVideoStatsVisible,
          builder: (BuildContext context, bool _, Widget? _) =>
              VideoPortraitLiveOverlay(
                key: const ValueKey<String>('video-portrait-live-overlay'),
                apple: _appleChrome,
                status: status,
                back: (
                  key: const ValueKey<String>('video-portrait-live-back'),
                  icon: _videoControlItemIcon(VideoControlItem.back),
                  tooltip: _videoControlItemTooltip(VideoControlItem.back),
                  onPressed: () => unawaited(_handleBackOrExit()),
                ),
                actions: _portraitLiveTopActions,
                bottomActions: _portraitLiveBottomActions,
                fullscreen: (
                  key: const ValueKey<String>('video-portrait-live-fullscreen'),
                  icon: _videoControlItemIcon(VideoControlItem.fullscreen),
                  tooltip: _videoControlItemTooltip(
                    VideoControlItem.fullscreen,
                  ),
                  onPressed: _openLandscapeFromLiveOverlay,
                ),
              ),
        ),
      ),
    );
  }

  /// The fraction of the height the user gave the video of the live layout; null
  /// follows its shape. The layout and the lookup card's top edge
  /// ([_VideoFushiPageState._portraitVideoBottom]) both go by this one; what the
  /// keyboard takes from it, the layout tells afterwards.
  double? get _portraitStripFraction {
    if (!_portraitLiveChatOnlyNow) return null;
    final double fraction =
        _portraitStripFractionDrag ?? appModel.videoPortraitStripFraction;
    return fraction > 0 ? fraction : null;
  }

  /// Ends a drag of the line between video and chat. With [fraction] it is
  /// remembered (0 = the video's shape decides again).
  void _endPortraitStripDrag({double? fraction}) {
    if (fraction != null) {
      unawaited(appModel.setVideoPortraitStripFraction(fraction));
    } else if (_portraitStripFractionDrag == null) {
      return;
    }
    _rebuild(() => _portraitStripFractionDrag = null);
  }

  /// The handle between the video and the [chat] of the live layout.
  VideoPortraitStripResize _portraitStripResize(VideoLiveChatController chat) {
    final ColorScheme cs = _videoChromeColorScheme(context);
    return VideoPortraitStripResize(
      onChanged: (double fraction) =>
          _rebuild(() => _portraitStripFractionDrag = fraction),
      onEnd: () => _endPortraitStripDrag(fraction: _portraitStripFractionDrag),
      onCancel: _endPortraitStripDrag,
      onReset: () => _endPortraitStripDrag(fraction: 0),
      label: TwitchText.resizeVideo,
      color: cs.onSurfaceVariant.withValues(alpha: 0.7),
      background: VideoLiveChatPanel.surfaceColor(
        context,
        colorScheme: cs,
        realtime: chat.realtime,
      ),
    );
  }

  /// The live overlay's rotate button: the same rotation as the player's own,
  /// remembered so that back returns to portrait first.
  void _openLandscapeFromLiveOverlay() {
    _toggleVideoScreenOrientation();
    _landscapeFromLiveOverlay = true;
  }

  /// Turns back to portrait if the live overlay is what turned the screen.
  /// Returns true when it did, so that back goes no further.
  bool _leaveLiveOverlayLandscape() {
    if (!_landscapeFromLiveOverlay || !mounted || _screenIsPortrait(context)) {
      return false;
    }
    _toggleVideoScreenOrientation();
    return true;
  }

  /// 竖屏学习版式在场时，把「打开字幕列表 / 选集 / 章节」改成切到下半屏对应页签。
  /// 返回 true = 已处理（调用方不再开横屏那套侧栏 / 横轨）。
  bool _routeToPortraitPane(VideoPortraitTab tab) {
    if (!mounted) return false;
    if (_portraitLayoutKind(context) == VideoPortraitLayoutKind.none) {
      return false;
    }
    if (_portraitLiveChatOnlyNow) {
      // There are no panes to switch between; the chat is already on screen.
      if (tab != VideoPortraitTab.chat) _showOsd(t.video_portrait_no_cue);
      return true;
    }
    _portraitTab.value = tab;
    return true;
  }

  /// 竖屏学习版式（[kind] 非 none）：视频条 + 当前句 + 页签 + 浮动工具栏。只有实时
  /// 聊天、没有字幕的源（[_portraitLiveChatOnlyNow]）则是视频条 + 聊天栏。
  Widget _buildPortraitLayout(
    VideoPlayerController controller,
    Widget video,
    VideoPortraitLayoutKind kind,
  ) {
    // 横屏时开着的选集横轨在竖屏版式里不渲染（选集是页签），但它的可见标记还会让控件
    // 层整体忽略指针——转进竖屏时收掉它、切到选集页签。
    if (_episodeListVisible.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_episodeListVisible.value) return;
        _closeEpisodeList();
        _portraitTab.value = VideoPortraitTab.episodes;
      });
    }
    final VideoLiveChatController? chatOnly = _portraitLiveChatOnlyNow
        ? _liveChat
        : null;
    final Widget layout = VideoPortraitLayout(
      key: const ValueKey<String>('video-portrait-layout'),
      kind: kind,
      videoAspectRatio: _videoAspectRatio,
      stripFraction: _portraitStripFraction,
      stripResize: chatOnly == null ? null : _portraitStripResize(chatOnly),
      onVideoBottom: (double bottom) => _portraitVideoBottom = bottom,
      video: _webMode ? _wrapWebVideoSurface(video) : video,
      currentCue: chatOnly != null
          ? null
          : VideoPortraitCurrentCue(
              listenable: controller,
              currentCue: () => controller.currentCue,
              onLookup: _handleSubtitleListLookup,
              onTapCue: _handleSubtitleJumpTap,
              emptyHint: t.video_portrait_no_cue,
              fontFamily: appModel.subtitleFontFamily,
              fontSize: 22 * _videoUiScale,
            ),
      pane: (EdgeInsets insets) => chatOnly != null
          ? _portraitLiveChatPane(chatOnly, insets)
          : VideoPortraitPane(
              tabs: _portraitTabs(controller),
              selected: _portraitTab,
              onSelect: (VideoPortraitTab tab) => _portraitTab.value = tab,
              insets: insets,
              trailing: <Widget>[_portraitMineQueueButton()],
            ),
      toolbar: chatOnly != null ? null : _portraitToolbar(controller),
    );
    // 设置 / 速度 / 画质等侧栏挂在整页上（手机竖屏是贴底面板），不压进视频那一条。
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[layout, _buildVideoSidePanelOverlay(controller)],
    );
  }

  /// 下半屏页签：字幕列表常驻；有选集（播放列表）才出选集，有内封章节才出章节，有聊天
  /// 回放才出聊天回放。
  List<VideoPortraitTabSpec> _portraitTabs(VideoPlayerController controller) {
    return <VideoPortraitTabSpec>[
      VideoPortraitTabSpec(
        tab: VideoPortraitTab.subtitles,
        icon: FushiIcons.subtitles,
        label: t.video_subtitle_list,
        builder: (BuildContext context, EdgeInsets insets) => LayoutBuilder(
          builder: (BuildContext _, BoxConstraints box) =>
              _buildSubtitleJumpPanel(
                controller,
                key: const ValueKey<String>('video-portrait-subtitle-panel'),
                width: box.maxWidth,
                safeInsets: EdgeInsets.only(bottom: insets.bottom),
                colorScheme: _videoChromeColorScheme(context),
              ),
        ),
      ),
      if (_isPlaylist)
        VideoPortraitTabSpec(
          tab: VideoPortraitTab.episodes,
          icon: FushiIcons.playlist,
          label: t.video_episode_list,
          builder: (BuildContext context, EdgeInsets insets) => Padding(
            padding: insets,
            child: Align(
              alignment: Alignment.topCenter,
              child: VideoEpisodePanel(
                key: const ValueKey<String>('video-portrait-episode-panel'),
                episodes: _episodePanelEntries(),
                currentIndex: _currentEpisode,
                onTapEpisode: _handleEpisodeListTap,
                onClose: () => _portraitTab.value = VideoPortraitTab.subtitles,
                colorScheme: Theme.of(context).colorScheme,
                title: t.video_episode_list,
                emptyHint: t.video_episode_list_empty,
                seasonLabelOf: _episodeSeasonLabel,
                fontSize: _episodePanelFontSize,
              ),
            ),
          ),
        ),
      if (_hasChapters)
        VideoPortraitTabSpec(
          tab: VideoPortraitTab.chapters,
          icon: FushiIcons.numberedList,
          label: t.video_chapters,
          builder: (BuildContext context, EdgeInsets insets) => Padding(
            padding: insets,
            // 当前章随播放位置变，跟着播放器重建。
            child: ListenableBuilder(
              listenable: controller,
              builder: (BuildContext _, Widget? __) =>
                  _buildChapterSidePanel(controller),
            ),
          ),
        ),
      // YouTube 直播回放有聊天回放才出（拍板台 zTedU_pOQF）。
      if (_liveChat case final VideoLiveChatController chat)
        _portraitLiveChatTab(chat),
    ];
  }

  /// The live layout's lower part: the chat with no tabs, and the mining queue
  /// entry only while something is queued, so it takes no room otherwise.
  Widget _portraitLiveChatPane(
    VideoLiveChatController chat,
    EdgeInsets insets,
  ) {
    return ValueListenableBuilder<int>(
      valueListenable: _stagedMineCount,
      builder: (BuildContext context, int queued, Widget? _) =>
          VideoPortraitPane(
            tabs: <VideoPortraitTabSpec>[_portraitLiveChatTab(chat)],
            selected: _portraitTab,
            onSelect: (VideoPortraitTab tab) => _portraitTab.value = tab,
            insets: insets,
            trailing: <Widget>[if (queued > 0) _portraitMineQueueButton()],
          ),
    );
  }

  /// 页签行尾部的「待写入 Anki」入口：只在「看完再制卡」列表里有卡时出现，角标是张数。
  Widget _portraitMineQueueButton() {
    return ValueListenableBuilder<int>(
      valueListenable: _stagedMineCount,
      builder: (BuildContext context, int count, Widget? _) {
        if (count <= 0) return const SizedBox.shrink();
        return FushiPressScale(
          child: FushiIconButtonControl(
            key: const ValueKey<String>('video-portrait-mine-queue'),
            tooltip: t.video_mine_queue_title,
            icon: FushiBadgeControl.count(
              count: count,
              child: const FushiIcon(FushiIcons.ankiCard),
            ),
            onPressed: () => unawaited(_openVideoMineQueue()),
          ),
        );
      },
    );
  }

  /// 底部纯图标浮动工具栏：上一句 / 播放 / 下一句 / 循环本句 / 收藏本句。
  Widget _portraitToolbar(VideoPlayerController controller) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        controller,
        controller.loopCurrentCueListenable,
      ]),
      builder: (BuildContext context, Widget? _) {
        final AudioCue? cue = _currentCueForAction();
        final bool favorited = cue != null && _isCueFavorited(cue);
        return videoPortraitToolbar(
          items: <FushiToolbarItem>[
            FushiToolbarItem(
              key: const ValueKey<String>('video-portrait-prev-cue'),
              icon: FushiIcons.skipPrevious,
              label: t.video_control_previous_cue,
              onPressed: () =>
                  unawaited(_skipCueAndPokeControls(forward: false)),
            ),
            FushiToolbarItem(
              key: const ValueKey<String>('video-portrait-play'),
              icon: controller.isPlaying ? FushiIcons.pause : FushiIcons.play,
              label: t.video_control_play_pause,
              emphasized: true,
              onPressed: () => unawaited(controller.playOrPause()),
            ),
            FushiToolbarItem(
              key: const ValueKey<String>('video-portrait-next-cue'),
              icon: FushiIcons.skipNext,
              label: t.video_control_next_cue,
              onPressed: () =>
                  unawaited(_skipCueAndPokeControls(forward: true)),
            ),
            FushiToolbarItem(
              key: const ValueKey<String>('video-portrait-loop-cue'),
              icon: FushiIcons.repeatOne,
              label: ShortcutAction.videoToggleLoopCurrentSubtitle.label,
              selected: controller.loopCurrentCue,
              onPressed: _toggleLoopCurrentCue,
            ),
            FushiToolbarItem(
              key: const ValueKey<String>('video-portrait-favorite'),
              icon: FushiIcons.star,
              label: ShortcutAction.videoToggleFavoriteSentence.label,
              selected: favorited,
              onPressed: () => unawaited(_toggleFavoriteCurrentCue()),
            ),
          ],
        );
      },
    );
  }

  /// 手机 / 平板正竖着（任何竖屏版式）：查词卡从底部升起、不盖住视频条。
  ///
  /// 这个判据在根 Overlay 浮层栈的 layout 回调里被读（mixin 的停靠判断），不能借本页
  /// `context` 查 MediaQuery（浮层可能比本页 element 活得久、且不在本页 build 里）——
  /// 直接看平台视图的物理尺寸。
  bool get _portraitScreen {
    if (!mounted || !isMobilePlatform) return false;
    final Size? size =
        WidgetsBinding.instance.platformDispatcher.implicitView?.physicalSize;
    return size != null && size.height > size.width;
  }

  /// 竖屏查词卡最高升到的位置：学习版式 = 视频条下沿（视频始终看得见）；画面铺满时 = 0。
  /// 取版式 build 时记下的值（[_VideoFushiPageState._portraitVideoBottom]），理由同上。
  double _portraitLookupTopReserve(Size screen) =>
      _portraitVideoBottom.clamp(0, screen.height).toDouble();

  /// 直播聊天旁停靠的查词卡的几档高度。
  VideoLiveLookupHeights _liveLookupHeights(Size screen) =>
      VideoLiveLookupHeights(
        screen: screen,
        videoBottom: _portraitLookupTopReserve(screen),
        remembered: appModel.videoPortraitLookupHeight,
      );

  /// 竖屏查词卡高度：拖动中跟手，否则收起半屏 / 拉满到视频下沿；直播聊天旁是用户拖到
  /// 的那个高度。
  double _portraitLookupSheetHeight(Size screen) {
    final double? dragging = _portraitLookupDragHeight;
    if (_portraitLiveLayout) {
      final VideoLiveLookupHeights heights = _liveLookupHeights(screen);
      return dragging == null
          ? heights.at(_liveLookupRest)
          : heights.clamp(dragging);
    }
    final double reserve = _portraitLookupTopReserve(screen);
    final double full = math.max(0, screen.height - reserve);
    if (dragging != null) return dragging.clamp(0, full).toDouble();
    return videoPortraitLookupSheetHeight(
      screen: screen,
      videoBottom: reserve,
      expanded: _portraitLookupExpanded,
    );
  }

  /// Moves the card docked next to the live chat to [rest], and with [height]
  /// remembers that height for the next lookups (0 = half the screen again).
  void _restLiveLookup(VideoLiveLookupRest rest, {double? height}) {
    if (height != null) {
      unawaited(appModel.setVideoPortraitLookupHeight(height));
    }
    _rebuild(() {
      _liveLookupRest = rest;
      _portraitLookupDragHeight = null;
    });
  }

  /// 竖屏查词卡顶上的拖动条（根 Overlay 浮层栈里、卡片上沿之上）：上拉拉满到视频下沿，
  /// 下拉收回半屏；点一下在两档间切换。卡片本体是原生 WebView，拖动条必须是卡片外的
  /// Flutter 层才收得到手势。
  ///
  /// 直播聊天旁（[_portraitLiveLayout]）松手停在哪就是哪、并记住；点一下在这个高度与
  /// 拉满之间切换；双击回到半屏。双击只在这里接：别处的单击不必等双击判完。
  Widget _buildPortraitLookupDragHandle(Size screen, ColorScheme cs) {
    final double height = _portraitLookupSheetHeight(screen);
    final bool live = _portraitLiveLayout;
    // 与 resolvePopupRect 停靠分支同一几何（纵向留白 6），拖动条贴在卡片上沿外侧。
    final Rect dock = dockedPopupRect(
      screen: screen,
      dockedHeight: height,
      topReserve: _portraitLookupTopReserve(screen),
    );
    const double handleHeight = 28;
    return Positioned(
      left: 0,
      right: 0,
      top: math.max(0, dock.top - handleHeight),
      height: handleHeight,
      child: Semantics(
        button: true,
        label: t.video_portrait_lookup_resize,
        child: GestureDetector(
          key: const ValueKey<String>('video-portrait-lookup-handle'),
          behavior: HitTestBehavior.opaque,
          onTap: live
              ? () => _restLiveLookup(
                  _liveLookupHeights(screen).afterTap(_liveLookupRest),
                )
              : () => _rebuild(() {
                  _portraitLookupExpanded = !_portraitLookupExpanded;
                  _portraitLookupDragHeight = null;
                }),
          onDoubleTap: live
              ? () => _restLiveLookup(VideoLiveLookupRest.remembered, height: 0)
              : null,
          onVerticalDragStart: (DragStartDetails _) =>
              _rebuild(() => _portraitLookupDragHeight = height),
          onVerticalDragUpdate: (DragUpdateDetails details) => _rebuild(
            () => _portraitLookupDragHeight =
                (_portraitLookupDragHeight ?? height) - details.delta.dy,
          ),
          onVerticalDragEnd: (DragEndDetails details) {
            if (live) {
              _restLiveLookup(
                VideoLiveLookupRest.remembered,
                height: _portraitLookupSheetHeight(screen),
              );
              return;
            }
            final double reserve = _portraitLookupTopReserve(screen);
            final double full = screen.height - reserve;
            final double half = screen.height / 2;
            final double current = _portraitLookupDragHeight ?? height;
            final double velocity = details.primaryVelocity ?? 0;
            // 甩动看方向，慢拖看停在哪档更近。
            final bool expand = velocity.abs() > 300
                ? velocity < 0
                : (current - full).abs() < (current - half).abs();
            _rebuild(() {
              _portraitLookupExpanded = expand;
              _portraitLookupDragHeight = null;
            });
          },
          onVerticalDragCancel: () =>
              _rebuild(() => _portraitLookupDragHeight = null),
          child: Center(
            child: Container(
              width: 40,
              height: 5,
              // M3 底部面板拖动条：全圆角胶囊。
              decoration: ShapeDecoration(
                shape: const StadiumBorder(),
                color: cs.onSurfaceVariant.withValues(alpha: 0.7),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
