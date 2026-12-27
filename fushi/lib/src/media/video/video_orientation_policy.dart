import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:flutter/services.dart' show DeviceOrientation;

/// 视频页的屏幕方向与竖屏版式判据（拍板台 P9AS-fvjJh「安卓端视频竖屏播放」）。
///
/// 纯 Dart、不碰平台：页面只消费这里的结论去调 `SystemChrome.setPreferredOrientations`
/// 与选版式，判据本身可在 headless 环境单测（`test/media/video/
/// video_orientation_policy_test.dart`）。
///
/// 背景：视频页以前在移动端全程只允许两个横屏（TODO-099 / BUG-221）。BUG-221 的病根是
/// media_kit 退全屏时 `setPreferredOrientations([])` 放开全部方向、把设备弹回竖屏——
/// 不是「竖屏」本身有问题。竖屏版式上线后方向仍只有一个拥有者（视频页），方向集一律由
/// [videoDeviceOrientationsFor] 给出，**永不是空列表**，也永不含倒置竖屏。

/// 进入视频时用什么方向（设置项，键 `video_entry_orientation`）。
enum VideoEntryOrientation {
  /// 横屏（默认，老用户习惯不变）。
  landscape('landscape'),

  /// 按视频比例：竖版视频（宽 < 高）竖屏，其余横屏。比例没出来之前先横屏。
  videoAspect('video_aspect'),

  /// 跟随手机旋转（竖屏 + 两个横屏，不含倒置）。
  sensor('sensor');

  const VideoEntryOrientation(this.storageValue);

  /// 落库值（冻结，不随枚举名改）。
  final String storageValue;

  /// 解析落库值；未知 / 空值回落默认 [landscape]。
  static VideoEntryOrientation fromStorage(String? value) {
    for (final VideoEntryOrientation v in VideoEntryOrientation.values) {
      if (v.storageValue == value) return v;
    }
    return VideoEntryOrientation.landscape;
  }
}

/// 视频页当前实际锁定的方向集。
enum VideoOrientationLock {
  /// 只允许两个横屏。
  landscape('landscape'),

  /// 只允许正向竖屏。
  portrait('portrait'),

  /// 竖屏 + 两个横屏，跟手机转。
  sensor('sensor');

  const VideoOrientationLock(this.storageValue);

  /// 「记住每部作品的方向」的落库值（只会存 [landscape] / [portrait]）。
  final String storageValue;

  /// 解析每部作品记住的方向；只认 landscape / portrait，其余（含 sensor、空串）返回 null。
  static VideoOrientationLock? fromRemembered(String? value) {
    if (value == VideoOrientationLock.landscape.storageValue) {
      return VideoOrientationLock.landscape;
    }
    if (value == VideoOrientationLock.portrait.storageValue) {
      return VideoOrientationLock.portrait;
    }
    return null;
  }
}

/// 视频宽高比（宽 / 高）；尺寸未知或非法时 null。
double? videoAspectRatioOf(int? width, int? height) {
  if (width == null || height == null || width <= 0 || height <= 0) {
    return null;
  }
  return width / height;
}

/// 竖版视频（9:16 一类）：宽高比 < 1。
bool isPortraitVideo(double? aspectRatio) =>
    aspectRatio != null && aspectRatio < 1;

/// 解析视频页该锁的方向集。
///
/// [override] 是本次会话里用户点「转竖屏 / 转横屏」或「记住每部作品的方向」恢复出来的
/// 显式方向，优先于设置；为 null 时按 [entry] 设置：
///   * [VideoEntryOrientation.landscape] → 横屏；
///   * [VideoEntryOrientation.videoAspect] → 竖版视频竖屏，其余（含比例未知）横屏；
///   * [VideoEntryOrientation.sensor] → 跟手机转。
VideoOrientationLock resolveVideoOrientationLock({
  required VideoEntryOrientation entry,
  VideoOrientationLock? override,
  double? videoAspectRatio,
}) {
  if (override != null) return override;
  return switch (entry) {
    VideoEntryOrientation.landscape => VideoOrientationLock.landscape,
    VideoEntryOrientation.videoAspect =>
      isPortraitVideo(videoAspectRatio)
          ? VideoOrientationLock.portrait
          : VideoOrientationLock.landscape,
    VideoEntryOrientation.sensor => VideoOrientationLock.sensor,
  };
}

/// [lock] 对应的方向集。**永不为空**（空列表 = 放开全部方向含倒置，BUG-221 病根）。
List<DeviceOrientation> videoDeviceOrientationsFor(VideoOrientationLock lock) {
  return switch (lock) {
    VideoOrientationLock.landscape => const <DeviceOrientation>[
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ],
    VideoOrientationLock.portrait => const <DeviceOrientation>[
      DeviceOrientation.portraitUp,
    ],
    VideoOrientationLock.sensor => const <DeviceOrientation>[
      DeviceOrientation.portraitUp,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ],
  };
}

/// 「转竖屏 / 转横屏」按钮按下后的目标方向：看**当前屏幕实际是不是竖的**，而不是看锁，
/// 这样跟随旋转模式下也是「转到另一边并锁住」。
VideoOrientationLock videoOrientationToggleTarget({
  required bool screenIsPortrait,
}) => screenIsPortrait
    ? VideoOrientationLock.landscape
    : VideoOrientationLock.portrait;

/// 竖屏时视频页用哪种版式。
enum VideoPortraitLayoutKind {
  /// 不是竖屏学习版式：横屏、桌面、小窗、竖版视频（铺满屏幕，字幕压在画面上、操作
  /// 按钮竖排在右边——即普通播放布局），或用户关了「竖屏时显示字幕列表」。
  none,

  /// 手机竖屏：视频贴顶，下面是当前句 + 页签面板（字幕 / 选集 / 章节），底部浮动工具栏。
  stacked,

  /// 平板竖屏（宽 ≥ [kVideoPortraitSplitMinWidth]）：左边视频 + 当前句 + 工具栏，右边页签面板。
  split,
}

/// 平板竖屏改左右分栏的最小宽度（dp）。
const double kVideoPortraitSplitMinWidth = 600;

/// Whether the source has a live chat and nothing to study from, so that the
/// portrait layout is the video and the chat alone: no current line, tabs or
/// study toolbar. [subtitleSelected] covers a track that has no text cues yet, or
/// is graphical.
bool videoPortraitShowsLiveChatOnly({
  required bool hasRealtimeChat,
  required bool hasSubtitleCues,
  required bool subtitleSelected,
}) => hasRealtimeChat && !hasSubtitleCues && !subtitleSelected;

/// Whether the video strip of the live-only layout ([liveChatOnly]) carries its
/// own corner controls. Only where the player draws no bars at the strip's
/// width, as on a phone: a wider strip keeps its bars, which already offer them.
bool videoPortraitShowsLiveOverlay({
  required VideoPortraitLayoutKind kind,
  required bool liveChatOnly,
  required bool playerDrawsBars,
}) => kind != VideoPortraitLayoutKind.none && liveChatOnly && !playerDrawsBars;

/// 解析竖屏版式。[liveChatOnly]（[videoPortraitShowsLiveChatOnly]）不受「竖屏时
/// 显示字幕列表」开关影响：那个开关说的是字幕列表。
VideoPortraitLayoutKind resolveVideoPortraitLayout({
  required bool mobile,
  required Size screen,
  required double? videoAspectRatio,
  required bool showSubtitleList,
  required bool miniSurface,
  bool liveChatOnly = false,
}) {
  if (!mobile || miniSurface) return VideoPortraitLayoutKind.none;
  if (screen.height <= screen.width) return VideoPortraitLayoutKind.none;
  // 竖版视频竖屏看：画面本来就是竖的，铺满屏幕即可，不再切上下两块。
  if (isPortraitVideo(videoAspectRatio)) return VideoPortraitLayoutKind.none;
  if (!showSubtitleList && !liveChatOnly) return VideoPortraitLayoutKind.none;
  return screen.width >= kVideoPortraitSplitMinWidth
      ? VideoPortraitLayoutKind.split
      : VideoPortraitLayoutKind.stacked;
}

/// The least and the most of the height the user can give the video of the
/// portrait live layout.
const double kVideoPortraitStripMinFraction = 0.18;
const double kVideoPortraitStripMaxFraction = 0.60;

/// The height the chat keeps below a strip the user sized.
const double kVideoPortraitLiveChatMinHeight = 160;

/// The room between the video and the chat that shows the handle to size them.
const double kVideoPortraitSplitGap = 16;

/// [height] as the user can have it for the video of the portrait live layout,
/// with [availableHeight] for video and chat together. The chat keeps
/// [kVideoPortraitLiveChatMinHeight], unless that left the video less than its
/// own least.
double videoPortraitCustomStripHeight({
  required double availableHeight,
  required double height,
}) {
  if (availableHeight <= 0) return 0;
  final double least = availableHeight * kVideoPortraitStripMinFraction;
  final double most = math.min(
    availableHeight * kVideoPortraitStripMaxFraction,
    availableHeight - kVideoPortraitLiveChatMinHeight - kVideoPortraitSplitGap,
  );
  return height.clamp(least, math.max(least, most)).toDouble();
}

/// 竖屏版式里视频那一条的高度：按视频比例（未知按 16:9），比例夹在 1:1..2.4:1 之间
/// （再宽的片子也不至于扁成一条线），且不超过可用高度的 [maxFraction]。
///
/// [customFraction] 是用户给直播版式拖出来的占比（见 [videoPortraitCustomStripHeight]）；
/// null = 没拖过，按上面的比例算。画面按比例缩放进这一条，拖高了上下留黑边、不裁切。
double videoPortraitStripHeight({
  required double width,
  required double availableHeight,
  double? videoAspectRatio,
  double maxFraction = 0.45,
  double? customFraction,
}) {
  if (customFraction != null) {
    return videoPortraitCustomStripHeight(
      availableHeight: availableHeight,
      height: availableHeight * customFraction,
    );
  }
  final double aspect = (videoAspectRatio ?? 16 / 9).clamp(1.0, 2.4);
  final double natural = width / aspect;
  final double cap = availableHeight * maxFraction;
  return natural < cap ? natural : cap;
}

/// 竖屏查词卡（底部弹出）的高度：收起 = 屏高一半，展开 = 拉到视频那条下沿。
/// [videoBottom] 是视频条下沿到屏顶的距离（竖版视频铺满时传 0）。
double videoPortraitLookupSheetHeight({
  required Size screen,
  required double videoBottom,
  required bool expanded,
}) {
  final double full = screen.height - videoBottom;
  final double half = screen.height / 2;
  final double height = expanded ? full : (half < full ? half : full);
  return height < 0 ? 0 : height;
}

/// Whether the lookup card of a [portrait] screen is docked at the bottom by the
/// page itself, whatever the dock switch says. It is where there is a subtitle
/// to keep clear of; next to a live chat alone ([liveLayout]) the user's own
/// switch ([dockPreferred]) decides between that and a floating card.
bool videoPortraitForcesLookupDock({
  required bool portrait,
  required bool liveLayout,
  required bool dockPreferred,
}) => portrait && (!liveLayout || dockPreferred);

/// The least height a lookup card docked next to a live chat can be given.
const double kVideoLiveLookupMinHeight = 160;

/// Which height a lookup card docked next to a live chat rests at.
enum VideoLiveLookupRest {
  /// The one the user gave it, or half the screen as long as they gave none.
  remembered,

  /// All the way up to the video.
  full,

  /// Half the screen, when the remembered height is [full] already.
  half,
}

/// The heights of a lookup card docked next to a live chat, on a [screen] whose
/// video ends at [videoBottom]. [remembered] is the height the user left it at;
/// 0 when they never did.
final class VideoLiveLookupHeights {
  VideoLiveLookupHeights({
    required Size screen,
    required double videoBottom,
    required double remembered,
  }) : full = math.max(0, screen.height - videoBottom),
       _halfScreen = screen.height / 2,
       _remembered = remembered;

  /// The room there is: the card never covers the video.
  final double full;
  final double _halfScreen;
  final double _remembered;

  double get half => math.min(_halfScreen, full);

  /// [height] as the card can have it. On a screen without room for the least
  /// height, all the room there is.
  double clamp(double height) =>
      height.clamp(math.min(kVideoLiveLookupMinHeight, full), full).toDouble();

  double at(VideoLiveLookupRest rest) => switch (rest) {
    VideoLiveLookupRest.remembered =>
      _remembered > 0 ? clamp(_remembered) : half,
    VideoLiveLookupRest.full => full,
    VideoLiveLookupRest.half => half,
  };

  bool _isFull(VideoLiveLookupRest rest) => at(rest) >= full - 1;

  /// A tap on the handle takes the card up to the video, and from there back to
  /// the remembered height, or to half the screen when that is no different.
  VideoLiveLookupRest afterTap(VideoLiveLookupRest rest) => !_isFull(rest)
      ? VideoLiveLookupRest.full
      : _isFull(VideoLiveLookupRest.remembered)
      ? VideoLiveLookupRest.half
      : VideoLiveLookupRest.remembered;
}

/// 平板竖屏左右分栏时右侧页签面板的宽度。
double videoPortraitSplitPaneWidth(double screenWidth) =>
    (screenWidth * 0.42).clamp(320.0, 480.0);

/// 竖屏学习版式里视频条下沿到屏顶的距离（含顶部安全区）。页面据此让查词卡展开时停在
/// 视频下沿（视频始终看得见），版式组件据此摆视频条——两边同一个函数，不各算各的。
/// [kind] 为 [VideoPortraitLayoutKind.none] 时返回 0（画面铺满，查词卡直接从底部升起）。
/// [customFraction] 见 [videoPortraitStripHeight]，只有手机的上下版式有这条分界线。
double videoPortraitVideoBottom({
  required VideoPortraitLayoutKind kind,
  required Size screen,
  required double topInset,
  double? videoAspectRatio,
  double? customFraction,
}) {
  final double columnWidth = switch (kind) {
    VideoPortraitLayoutKind.none => 0,
    VideoPortraitLayoutKind.stacked => screen.width,
    VideoPortraitLayoutKind.split =>
      screen.width - videoPortraitSplitPaneWidth(screen.width),
  };
  if (columnWidth <= 0) return 0;
  return topInset +
      videoPortraitStripHeight(
        width: columnWidth,
        availableHeight: screen.height - topInset,
        videoAspectRatio: videoAspectRatio,
        customFraction: kind == VideoPortraitLayoutKind.stacked
            ? customFraction
            : null,
      );
}

/// The width of the chat next to the video in landscape. [customWidth] is what
/// the user dragged it to; null follows the screen.
double videoLiveChatPanelWidth({
  required double screenWidth,
  double? customWidth,
}) => customWidth == null
    ? (screenWidth * 0.28).clamp(240.0, 420.0)
    : customWidth.clamp(200.0, math.max(240.0, screenWidth * 0.60)).toDouble();
