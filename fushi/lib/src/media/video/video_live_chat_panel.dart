import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/diagnostics/video_chat_load.dart';
import 'package:fushi/src/diagnostics/video_diag_log.dart';
import 'package:fushi/src/focus/fushi_focus_scroll.dart';
import 'package:fushi/src/media/video/live_chat_name_color.dart';
import 'package:fushi/src/media/video/subtitle_transcript_text.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_emote.dart';
import 'package:fushi/src/media/video/video_live_chat_emote_picker.dart';
import 'package:fushi/src/media/video/video_live_chat_emote_store.dart';
import 'package:fushi/src/media/video/video_sidebar_gamepad_host.dart';
import 'package:fushi/src/media/video/video_subtitle_jump_panel.dart'
    show VideoSubtitleJumpPanel, formatCueTimestamp;
import 'package:fushi/src/utils/adaptive/adaptive_platform.dart';
import 'package:fushi/src/utils/components/fushi_motion_tokens.dart';
import 'package:fushi/src/utils/components/fushi_press_scale.dart';
import 'package:fushi/src/utils/components/fushi_staggered_entrance.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_feedback.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_lists.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_inputs.dart';
import 'package:material_ui/material_ui.dart';

/// 播放头之前这么久以内发出的消息算「当前时刻」，整行高亮。
const int kVideoLiveChatCurrentWindowMs = 5000;

/// 列表离底部（最新消息）超过这么远就算用户在往回翻：停止跟随、冻结列表。
const double _kFollowBreakPx = 48;

/// A window lower than this is a phone on its side: the room under the video, or the
/// height beside it, is only a few rows of emotes.
const double _kLowWindow = 500;

/// How the list and the emote picker share the height that the header and the composer
/// leave. Shares, so that they fit whatever is left, next to an open keyboard too.
const int _kListShare = 2;
const int _kPickerShare = 3;
const int _kPickerShareLow = 6;

/// While the user types what to search for, which is with the keyboard open.
const int _kPickerShareSearching = 18;

/// The clock time of a live message, `HH:MM` on a 24 hour clock in the device's
/// time zone.
String liveChatClockTime(DateTime at) {
  final DateTime local = at.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:'
      '${local.minute.toString().padLeft(2, '0')}';
}

/// The text of a message, with what it was built from.
typedef _MessageSpan = ({
  List<LiveChatRun> runs,
  Color accent,
  double textSize,
  int decodeHeight,
  InlineSpan span,
});

/// Everything the emote picker is built from.
typedef _PickerInputs = ({
  LiveChatEmotePickerSource source,
  LiveChatEmoteStore store,
  int decodeHeight,
  ColorScheme colorScheme,
  Color background,
  bool headerScrolls,
  double bottomInset,
});

/// 命中聊天栏某条消息的某个字符（查词浮层 dismiss barrier 用，同字幕列表 BUG-874）。
typedef LiveChatHit = ({
  LiveChatEntry message,
  int graphemeIndex,
  Rect charRect,
  Rect anchorRect,
});

/// 给上层（查词浮层 dismiss barrier / 悬停查词）按全局坐标反查「点到的是聊天栏哪条
/// 消息哪个字符」的句柄，与 `VideoSubtitleListHitTester` 同范式：面板 build 时绑定，
/// 卸载时解绑。
class VideoLiveChatHitTester {
  LiveChatHit? Function(Offset globalPos, {bool exactOnly})? _impl;

  void bindHitTest(
    LiveChatHit? Function(Offset globalPos, {bool exactOnly}) impl,
  ) => _impl = impl;

  /// 面板卸载时解绑——只解自己绑的那份（横屏侧栏收起动画期间竖屏页签可能已经绑上）。
  void unbind(LiveChatHit? Function(Offset globalPos, {bool exactOnly}) impl) {
    if (_impl == impl) _impl = null;
  }

  /// [exactOnly]：只在点落在字形盒内才命中（barrier 判定「点空白想关浮层」用）。
  LiveChatHit? hitTest(Offset globalPos, {bool exactOnly = false}) =>
      _impl?.call(globalPos, exactOnly: exactOnly);
}

/// 列表此刻显示到哪：跟随时 = 播放头；用户往回翻时冻结在翻之前的那一刻（新消息先不
/// 往列表里插——倒序列表在顶端插行会把正在看的内容顶走）。往回拖播放头时取更早的那个。
int videoLiveChatShownUntilMs({
  required int positionMs,
  required bool following,
  required int? frozenAtMs,
}) {
  if (following || frozenAtMs == null) return positionMs;
  return math.min(positionMs, frozenAtMs);
}

/// [message] 是否落在「当前时刻」高亮窗口里。
bool videoLiveChatIsCurrent(LiveChatEntry message, int positionMs) =>
    message.offsetMs <= positionMs &&
    message.offsetMs > positionMs - kVideoLiveChatCurrentWindowMs;

/// YouTube 直播回放的聊天回放栏（拍板台 zTedU_pOQF，方案 b）：跟随播放的聊天列表。
///
/// - 只列出「播放到此刻已经发出」的消息，最新的在最下面，当前时刻那几条整行高亮；
/// - 点消息里的字直接查词（不必暂停，列表是静止文字），查词 / 制卡走页面传进来的
///   [onLookup]（与字幕列表同一条链路）；
/// - 手动往上翻就停止跟随、列表冻结，底部浮出「回到当前」；点它回到底部继续跟随。
///
/// 横屏是画面右侧的推挤式侧栏（与字幕列表同一套），竖屏学习版式里是下半屏的一个页签；
/// 两处都用这一个组件。
class VideoLiveChatPanel extends StatefulWidget {
  const VideoLiveChatPanel({
    required this.chat,
    required this.onLookup,
    required this.colorScheme,
    required this.width,
    this.safeAreaInsets = EdgeInsets.zero,
    this.showAuthor = true,
    this.onClose,
    this.hitTester,
    this.lookupHighlightOf,
    this.onSelection,
    this.headerBanner,
    this.fontSize = 14,
    this.fontFamily,
    this.gamepadController,
    this.emoteStore,
    super.key,
  });

  final VideoSidebarGamepadController? gamepadController;

  final VideoLiveChatController chat;

  /// Where the pictures of emotes come from; null = [LiveChatEmoteStore.shared].
  final LiveChatEmoteStore? emoteStore;
  final void Function(LiveChatEntry, int, int, Rect)? onSelection;

  /// Optional compact header widget placed above the chat stream (used by
  /// Twitch to display the tappable channel bar without altering YouTube chat).
  final Widget? headerBanner;

  /// 点消息第 [graphemeIndex] 个字位查词；[charRect] 是被点字符的全局矩形。
  final void Function(LiveChatEntry message, int graphemeIndex, Rect charRect)
  onLookup;

  final ColorScheme colorScheme;
  final double width;

  /// 贴边侧栏铺进系统安全区时，内容要让出的那一截（同字幕列表）。
  final EdgeInsets safeAreaInsets;

  /// 是否显示发送者名字（设置「聊天栏显示用户名」）。
  final bool showAuthor;

  /// 头部关闭钮；null = 不出（竖屏页签里常驻）。
  final VoidCallback? onClose;

  final VideoLiveChatHitTester? hitTester;

  /// 这条消息上正在查的词（主题色底色带），null = 不高亮。
  final SubtitleTranscriptHighlightRange? Function(LiveChatEntry message)?
  lookupHighlightOf;

  final double fontSize;
  final String? fontFamily;

  /// The panel's background, for the panel and for what has to look like part of
  /// it, such as the strip a side panel uncovers while it closes. A live chat in
  /// a dark theme is as dark as the theme goes, close to the video beside it;
  /// everything else keeps the colour of the subtitle list.
  static Color surfaceColor(
    BuildContext context, {
    required ColorScheme colorScheme,
    required bool realtime,
  }) => realtime && colorScheme.brightness == Brightness.dark
      ? colorScheme.surfaceContainerLowest
      : VideoSubtitleJumpPanel.columnSurfaceColor(
          context,
          colorScheme: colorScheme,
        );

  @override
  State<VideoLiveChatPanel> createState() => _VideoLiveChatPanelState();
}

class _VideoLiveChatPanelState extends State<VideoLiveChatPanel> {
  /// The composer's text, a copy of [VideoLiveChatController.draft].
  final TextEditingController _draft = TextEditingController();
  final Set<int> _pointers = {};
  LiveChatHit? _first, _last;

  void _syncFreeze() => widget.chat.freeze(
    this,
    !_following || _pointers.isNotEmpty || _first != null,
  );

  void _keepDraft() => widget.chat.draft = _draft.text;

  /// The chat is what changes the text besides the user: it clears a sent draft.
  void _showDraft() {
    if (_draft.text != widget.chat.draft) _draft.text = widget.chat.draft;
  }

  Future<void> _send() => widget.chat.sendDraft();

  final FocusNode _draftFocus = FocusNode();
  final FocusNode _emoteSearchFocus = FocusNode();

  /// Whether the emote picker is open. It then has the place of the keyboard.
  bool _picking = false;

  /// The picker as last built. Every batch of messages rebuilds this panel, and none
  /// of them changes it.
  (_PickerInputs, Widget)? _picker;

  /// The way back from the picker is typing on.
  void _toggleEmotes() {
    setState(() => _picking = !_picking);
    if (_picking) {
      _draftFocus.unfocus();
    } else {
      _draftFocus.requestFocus();
    }
  }

  void _onDraftFocus() {
    if (_draftFocus.hasFocus && _picking) setState(() => _picking = false);
  }

  /// The search takes the room of the list while it has the focus.
  void _onEmoteSearchFocus() {
    if (_picking) setState(() {});
  }

  void _writeEmote(LiveChatEmote emote) {
    // What is on its way must stay as it is, to be cleared when it was sent.
    if (widget.chat.sending) return;
    _draft.value = insertLiveChatEmote(_draft.value, emote.name);
  }

  Widget _realtimeBody(Widget child) => Listener(
    onPointerDown: (e) {
      _pointers.add(e.pointer);
      _syncFreeze();
    },
    onPointerCancel: (e) {
      _pointers.remove(e.pointer);
      _syncFreeze();
    },
    onPointerUp: (e) {
      _pointers.remove(e.pointer);
      _syncFreeze();
    },
    child: GestureDetector(
      onLongPressStart: (e) {
        setState(() => _first = _last = _hitTest(e.globalPosition));
        _syncFreeze();
      },
      onLongPressMoveUpdate: (e) {
        final LiveChatHit? hit = _hitTest(e.globalPosition);
        if (hit != null && hit.message.id == _first?.message.id) {
          setState(() => _last = hit);
        }
      },
      onLongPressCancel: _endSelection,
      onLongPressEnd: (_) {
        final LiveChatHit? a = _first, b = _last;
        if (a != null &&
            b != null &&
            widget.chat.messages.contains(a.message)) {
          if (a.graphemeIndex == b.graphemeIndex) {
            widget.onLookup(a.message, a.graphemeIndex, a.anchorRect);
          } else {
            widget.onSelection?.call(
              a.message,
              math.min(a.graphemeIndex, b.graphemeIndex),
              math.max(a.graphemeIndex, b.graphemeIndex) + 1,
              a.charRect.expandToInclude(b.charRect),
            );
          }
        }
        _endSelection();
      },
      child: child,
    ),
  );

  void _endSelection() {
    if (_first == null) return;
    setState(() => _first = _last = null);
    _syncFreeze();
  }

  final ScrollController _scroll = ScrollController();
  final Map<String, GlobalKey> _textKeys = <String, GlobalKey>{};
  final Map<String, LiveChatEntry> _keyedMessages = <String, LiveChatEntry>{};

  /// The text of each message as last built, by message id. Every batch rebuilds
  /// all rows; a line with emotes would be laid out again each time if they were
  /// new widgets.
  final Map<String, _MessageSpan> _spans = <String, _MessageSpan>{};

  LiveChatEmoteStore get _emotes =>
      widget.emoteStore ?? LiveChatEmoteStore.shared;

  /// The size emotes are decoded at, from the last build.
  late int _emoteDecodeHeight;

  bool _following = true;
  int? _frozenAtMs;

  // Gamepad row cursor. While it is on, a null [_gamepadSelectedId] means it
  // rides the newest message. Any older message is pinned by id and the list is
  // held, so an arriving batch cannot move what the reader is on.
  bool _gamepadSelecting = false;
  String? _gamepadSelectedId;

  /// Rows between the pinned message and the newest one, used when moderation
  /// removes the pinned message.
  int _gamepadSelectedIndex = 0;

  /// The row under the cursor as last built, for scrolling it into view.
  BuildContext? _gamepadRow;

  /// Message id of each row as last built. A controller hit reports a row index,
  /// and a batch may have arrived since that row was drawn.
  final Map<int, String> _rowIds = <int, String>{};

  late final VideoSidebarGamepadDelegate _gamepadDelegate =
      VideoSidebarGamepadDelegate(
        onEnter: _onGamepadEnter,
        onExit: _onGamepadExit,
        onMove: _onGamepadMove,
        onPage: _onGamepadPage,
        onActivate: _onGamepadActivate,
        onSecondaryAction: _onGamepadSecondaryAction,
        onScrollBy: _onGamepadScrollBy,
        onSelectAtGlobalPosition: _onGamepadSelectAtGlobalPosition,
      );

  VideoSidebarGamepadController? get _effectiveGamepadController =>
      widget.gamepadController ?? VideoSidebarGamepadHost.maybeOf(context);
  VideoSidebarGamepadController? _attachedGamepadController;

  /// The panel's background at the last build, for the sender colours.
  late Color _surface;
  Color _nameColor(int argb) => LiveChatNameColor.on(_surface, argb);

  /// 上次 build 用的「显示条数 / 高亮起点」：位置每 tick 都推，只在它们变了才重建。
  int _lastShownCount = -1;
  int _lastCurrentStart = -1;

  @override
  void initState() {
    super.initState();
    VideoChatLoad.panels++;
    _showDraft();
    _draft.addListener(_keepDraft);
    _draftFocus.addListener(_onDraftFocus);
    _emoteSearchFocus.addListener(_onEmoteSearchFocus);
    widget.chat.addListener(_onChatChanged);
    widget.chat.position.addListener(_onPosition);
    widget.chat.attachViewer();
    widget.hitTester?.bindHitTest(_hitTest);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final VideoSidebarGamepadController? nextGamepad =
        _effectiveGamepadController;
    if (!identical(_attachedGamepadController, nextGamepad)) {
      _attachedGamepadController?.detach(_gamepadDelegate);
      _attachedGamepadController = nextGamepad;
      nextGamepad?.attach(_gamepadDelegate);
    }
  }

  @override
  void didUpdateWidget(VideoLiveChatPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.gamepadController, widget.gamepadController)) {
      final VideoSidebarGamepadController? nextGamepad =
          _effectiveGamepadController;
      if (!identical(_attachedGamepadController, nextGamepad)) {
        _attachedGamepadController?.detach(_gamepadDelegate);
        _attachedGamepadController = nextGamepad;
        nextGamepad?.attach(_gamepadDelegate);
      }
    }
    if (!identical(oldWidget.chat, widget.chat)) {
      oldWidget.chat.removeListener(_onChatChanged);
      oldWidget.chat.position.removeListener(_onPosition);
      oldWidget.chat.freeze(this, false);
      oldWidget.chat.detachViewer();
      _showDraft();
      _first = _last = null;
      _picking = false;
      _picker = null;
      _pointers.clear();
      widget.chat.addListener(_onChatChanged);
      widget.chat.position.addListener(_onPosition);
      widget.chat.attachViewer();
      _resetFollow();
    }
    if (!identical(oldWidget.hitTester, widget.hitTester)) {
      oldWidget.hitTester?.unbind(_hitTest);
      widget.hitTester?.bindHitTest(_hitTest);
    }
  }

  @override
  void dispose() {
    VideoChatLoad.panels--;
    _attachedGamepadController?.detach(_gamepadDelegate);
    _attachedGamepadController = null;
    widget.chat.removeListener(_onChatChanged);
    widget.chat.position.removeListener(_onPosition);
    widget.chat.freeze(this, false);
    widget.chat.detachViewer();
    _draft.dispose();
    _draftFocus.dispose();
    _emoteSearchFocus.dispose();
    widget.hitTester?.unbind(_hitTest);
    _scroll.dispose();
    super.dispose();
  }

  bool _onGamepadScrollBy(double dy) {
    if (!mounted || !_scroll.hasClients) return false;
    final ScrollPosition p = _scroll.position;
    if (!p.hasContentDimensions) return false;
    // Live chat uses `reverse: true`, so offset 0 is the newest message at the
    // bottom: pushing stick down (+dy) moves toward 0 (newer), up (-dy) moves
    // toward older history.
    final double next = (p.pixels - dy).clamp(
      p.minScrollExtent,
      p.maxScrollExtent,
    );
    if (next == p.pixels) return false;
    if (next > p.minScrollExtent) {
      if (_following) setState(_holdList);
    } else if (!_following) {
      setState(_resumeFollow);
    }
    p.jumpTo(next);
    return true;
  }

  /// Stops following: a replay keeps showing up to this moment and a realtime
  /// chat holds new messages back until [_resumeFollow].
  void _holdList() {
    if (!_following) return;
    _following = false;
    _frozenAtMs = widget.chat.positionMs;
    _syncFreeze();
  }

  void _resumeFollow() {
    _gamepadSelectedId = null;
    if (_following) return;
    _following = true;
    _frozenAtMs = null;
    _syncFreeze();
  }

  void _resetFollow() {
    _following = true;
    _frozenAtMs = null;
    _gamepadSelectedId = null;
    _textKeys.clear();
    _keyedMessages.clear();
    _spans.clear();
    _rowIds.clear();
  }

  void _onChatChanged() {
    if (!mounted) return;
    if (VideoDiagLog.instance.enabled) VideoChatLoad.updates++;
    _showDraft();
    // 会话跳转换了窗口（列表清空）：之前冻结的位置已不在新窗口里，回到跟随。
    if (widget.chat.messages.isEmpty && !widget.chat.realtime) {
      _resetFollow();
    } else {
      _pruneTextKeys();
      _keepGamepadSelection();
    }
    setState(() {});
  }

  /// 会话窗口裁掉 / 跳走的消息不再保留字符命中用的 [GlobalKey]：长直播的消息可达十万条，
  /// 不裁的话两张表随观看时长无限增长，[_hitTest] 每次悬停都要把历史上见过的每一条扫一遍。
  /// 只留当前窗口里的（上限 = 会话的 maxMessages）。
  void _pruneTextKeys() {
    if (_textKeys.isEmpty) return;
    final Set<String> live = <String>{
      for (final LiveChatEntry m in widget.chat.messages) m.id,
    };
    _textKeys.removeWhere((String id, GlobalKey _) => !live.contains(id));
    _keyedMessages.removeWhere(
      (String id, LiveChatEntry _) => !live.contains(id),
    );
    _spans.removeWhere((String id, _MessageSpan _) => !live.contains(id));
  }

  void _onPosition() {
    if (!mounted) return;
    final ({int shown, int currentStart}) next = _layoutKey();
    if (next.shown == _lastShownCount &&
        next.currentStart == _lastCurrentStart) {
      return;
    }
    // A replay seek can drop the pinned message out of what is shown.
    _keepGamepadSelection();
    setState(() {});
  }

  int get _shownUntilMs => videoLiveChatShownUntilMs(
    positionMs: widget.chat.positionMs,
    following: _following,
    frozenAtMs: _frozenAtMs,
  );

  ({int shown, int currentStart}) _layoutKey() {
    final List<LiveChatEntry> messages = widget.chat.messages;
    if (widget.chat.realtime) return (shown: messages.length, currentStart: 0);
    final int pos = widget.chat.positionMs;
    return (
      shown: liveChatVisibleCount(messages, _shownUntilMs),
      currentStart: liveChatVisibleCount(
        messages,
        pos - kVideoLiveChatCurrentWindowMs,
      ),
    );
  }

  bool _onScroll(ScrollNotification n) {
    // 只认用户手势带来的滚动（拖动 / 甩动 / 滚轮），列表内容变化引起的不算。
    final bool userDriven =
        (n is ScrollUpdateNotification && n.dragDetails != null) ||
        n is UserScrollNotification;
    if (!userDriven) return false;
    final double pixels = n.metrics.pixels;
    if (_following && pixels > _kFollowBreakPx) {
      setState(() {
        _following = false;
        _frozenAtMs = widget.chat.positionMs;
      });
    } else if (!_following && pixels <= 1) {
      setState(() {
        _following = true;
        _frozenAtMs = null;
        _gamepadSelectedId = null;
      });
    }
    _syncFreeze();
    return false;
  }

  void _jumpToNow() {
    setState(_resumeFollow);
    if (_scroll.hasClients) {
      _scroll.animateTo(
        0,
        duration: fushiMotionDuration(context, FushiMotion.medium),
        curve: FushiMotion.standard,
      );
    }
  }

  /// Where [message] starts in its line. A live line starts with the time and the
  /// sender's name; the message ends it.
  static int _messageStart(
    SubtitleTranscriptSpanMap line,
    LiveChatEntry message,
  ) => line.textLength - message.text.length;

  LiveChatHit? _hitTest(Offset globalPos, {bool exactOnly = false}) {
    for (final MapEntry<String, GlobalKey> entry in _textKeys.entries) {
      final LiveChatEntry? message = _keyedMessages[entry.key];
      if (message == null) continue;
      final RenderObject? ro = entry.value.currentContext?.findRenderObject();
      if (ro is! RenderParagraph || !ro.attached) continue;
      final Offset local = ro.globalToLocal(globalPos);
      if (!(Offset.zero & ro.size).contains(local)) continue;
      final SubtitleListCharHit? hit = subtitleListCharHitFromParagraph(
        ro,
        message.text,
        textStart: _messageStart(
          SubtitleTranscriptSpanMap.of(ro.text),
          message,
        ),
        localPosition: local,
        globalPosition: globalPos,
        exactOnly: exactOnly,
      );
      if (hit == null) continue;
      return (
        message: message,
        graphemeIndex: hit.graphemeIndex,
        charRect: hit.charRect,
        anchorRect: hit.anchorRect,
      );
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = widget.colorScheme;
    final List<LiveChatEntry> messages = widget.chat.messages;
    final ({int shown, int currentStart}) key = _layoutKey();
    _lastShownCount = key.shown;
    _lastCurrentStart = key.currentStart;
    _surface = VideoLiveChatPanel.surfaceColor(
      context,
      colorScheme: cs,
      realtime: widget.chat.realtime,
    );
    _emoteDecodeHeight = liveChatEmoteDecodeHeightOf(context, widget.fontSize);
    final LiveChatEmotePickerSource? emotes = widget.chat.canSend
        ? widget.chat.emotePicker
        : null;
    final LiveChatEmotePickerSource? opened = _picking ? emotes : null;
    final bool low = MediaQuery.sizeOf(context).height < _kLowWindow;
    return Material(
      type: MaterialType.transparency,
      child: Container(
        width: widget.width + widget.safeAreaInsets.right,
        padding: EdgeInsets.only(
          top: widget.safeAreaInsets.top,
          right: widget.safeAreaInsets.right,
        ),
        color: _surface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildHeader(context, cs),
            const FushiDividerControl(height: 1),
            Expanded(
              flex: _kListShare,
              child: Stack(
                children: <Widget>[
                  Positioned.fill(
                    child: widget.chat.realtime
                        ? _realtimeBody(
                            _buildBody(context, cs, messages, key.shown),
                          )
                        : _buildBody(context, cs, messages, key.shown),
                  ),
                  _buildJumpToNow(context),
                ],
              ),
            ),
            if (widget.chat.canSend) ...<Widget>[
              const FushiDividerControl(height: 1),
              _buildComposer(cs, emotes, picking: opened != null),
            ],
            if (opened != null)
              Expanded(
                flex: _emoteSearchFocus.hasFocus
                    ? _kPickerShareSearching
                    : low
                    ? _kPickerShareLow
                    : _kPickerShare,
                child: _buildPicker(opened, headerScrolls: low),
              ),
          ],
        ),
      ),
    );
  }

  /// The bar to write from: one filled capsule with the send button inside, after the
  /// one for [emotes] if the chat has a picker. The send button lights up once there is
  /// something to send.
  Widget _buildComposer(
    ColorScheme cs,
    LiveChatEmotePickerSource? emotes, {
    required bool picking,
  }) => Padding(
    padding: EdgeInsets.fromLTRB(
      8,
      4,
      8,
      // The picker is what is at the bottom while it is open.
      4 + (picking ? 0 : widget.safeAreaInsets.bottom),
    ),
    child: FushiTextFieldControl(
      controller: _draft,
      focusNode: _draftFocus,
      enabled: !widget.chat.sending,
      textInputAction: TextInputAction.send,
      onSubmitted: (_) => _send(),
      decoration: InputDecoration(
        border: const FushiPillFieldBorder(),
        hintText: t.video_live_chat_input_hint,
        errorText: widget.chat.sendFailed
            ? t.video_live_chat_send_failed
            : null,
        suffixIcon: emotes == null
            ? _buildSend(cs)
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  FushiIconButtonControl(
                    key: const ValueKey<String>('video-live-chat-emote-toggle'),
                    tooltip: picking
                        ? emotes.text.keyboard
                        : emotes.text.tooltip,
                    icon: picking
                        ? const FushiIcon(FushiIcons.keyboard)
                        : const LiveChatEmoteIcon(),
                    color: cs.onSurfaceVariant,
                    onPressed: _toggleEmotes,
                  ),
                  _buildSend(cs),
                ],
              ),
      ),
    ),
  );

  Widget _buildSend(ColorScheme cs) => ValueListenableBuilder<TextEditingValue>(
    valueListenable: _draft,
    builder: (BuildContext _, TextEditingValue draft, Widget? _) =>
        FushiIconButtonControl(
          tooltip: t.send,
          icon: const FushiIcon(FushiIcons.arrowUp),
          color: cs.primary,
          onPressed: widget.chat.sending || draft.text.trim().isEmpty
              ? null
              : _send,
        ),
  );

  Widget _buildPicker(
    LiveChatEmotePickerSource source, {
    required bool headerScrolls,
  }) {
    final _PickerInputs inputs = (
      source: source,
      store: _emotes,
      decodeHeight: _emoteDecodeHeight,
      colorScheme: widget.colorScheme,
      background: _surface,
      headerScrolls: headerScrolls,
      bottomInset: widget.safeAreaInsets.bottom,
    );
    if (_picker case (
      final _PickerInputs last,
      final Widget picker,
    ) when last == inputs) {
      return picker;
    }
    final Widget picker = LiveChatEmotePicker(
      source: inputs.source,
      store: inputs.store,
      decodeHeight: inputs.decodeHeight,
      colorScheme: inputs.colorScheme,
      background: inputs.background,
      headerScrolls: inputs.headerScrolls,
      bottomInset: inputs.bottomInset,
      searchFocus: _emoteSearchFocus,
      onPick: _writeEmote,
    );
    _picker = (inputs, picker);
    return picker;
  }

  /// What the list has to keep clear at the bottom: nothing when the composer
  /// is there, which takes the inset itself.
  double get _listBottomInset =>
      widget.chat.canSend ? 0 : widget.safeAreaInsets.bottom;

  /// The title row. A channel bar ([VideoLiveChatPanel.headerBanner]) already
  /// says what this chat is, so it takes the title's place.
  Widget _buildHeader(BuildContext context, ColorScheme cs) {
    final VoidCallback? onClose = widget.onClose;
    final Widget? banner = widget.headerBanner;
    if (banner != null && onClose == null) return banner;
    return Padding(
      padding: EdgeInsets.only(
        left: banner == null ? 16 : 0,
        right: 4,
        top: 4,
        bottom: 4,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child:
                banner ??
                Text(
                  widget.chat.realtime
                      ? widget.chat.contextTitle ?? t.video_live_chat_live_title
                      : t.video_live_chat_title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: cs.onSurface,
                    fontSize: widget.fontSize + 1,
                    fontWeight: FontWeight.w600,
                  ),
                ),
          ),
          // 方案 b：Apple 风格是文字「完成」，MD3 是 ×。频道栏在场时两边都用 ×：文字按
          // 语言长短不一（Concluído），会把 200 宽的栏里频道栏的头像、徽章、箭头挤到溢出。
          if (onClose != null)
            if (banner == null && isGlassDesign(context))
              FushiTextButton(
                key: const ValueKey<String>('video-live-chat-close'),
                onPressed: onClose,
                child: Text(t.video_live_chat_done),
              )
            else
              FushiIconButtonControl(
                key: const ValueKey<String>('video-live-chat-close'),
                tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                icon: FushiIcon(FushiIcons.close, size: widget.fontSize + 4),
                color: cs.onSurfaceVariant,
                onPressed: onClose,
              ),
        ],
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    ColorScheme cs,
    List<LiveChatEntry> messages,
    int shown,
  ) {
    final LiveChatStatus status = widget.chat.status;
    if (status == LiveChatStatus.failed && shown == 0) {
      return _buildFailed(cs);
    }
    if (shown == 0) {
      final bool loading =
          status == LiveChatStatus.loading || status == LiveChatStatus.idle;
      final String message = widget.chat.realtime
          ? (loading
                ? _noticeText(widget.chat.notice ?? LiveChatNotice.connecting)
                : t.video_live_chat_waiting)
          : (loading ? t.video_live_chat_loading : t.video_live_chat_empty);
      return _buildHint(cs, message, loading: loading);
    }
    final int pos = widget.chat.positionMs;
    final TextStyle textStyle = TextStyle(
      color: cs.onSurface,
      fontSize: widget.fontSize,
      fontFamily: widget.fontFamily,
      height: 1.35,
    );
    // Where each message is now. Every new message moves all rows by one: the list
    // finds them again by their key and only builds the new one from nothing.
    late final Map<Key, int> indexOf = <Key, int>{
      for (int i = 0; i < shown; i++)
        ValueKey<String>(messages[shown - 1 - i].id): i,
    };
    // The boundary keeps what moves in here from painting the video beside it again.
    final Widget list = RepaintBoundary(
      child: NotificationListener<ScrollNotification>(
        onNotification: _onScroll,
        child: FushiEntranceScope(
          replayKey: widget.chat.videoId,
          child: ListView.builder(
            key: const ValueKey<String>('video-live-chat-list'),
            controller: _scroll,
            // 最新的在最下面：倒序列表的 0 号是最新一条，「停在底部」就是 offset 0。
            reverse: true,
            padding: EdgeInsets.only(bottom: _listBottomInset),
            itemCount: shown,
            findChildIndexCallback: (Key key) => indexOf[key],
            itemBuilder: (BuildContext context, int i) {
              final LiveChatEntry m = messages[shown - 1 - i];
              _rowIds[i] = m.id;
              return FushiStaggeredEntrance(
                // The list only looks at the key of the outermost widget.
                key: ValueKey<String>(m.id),
                index: i,
                child: MetaData(
                  behavior: HitTestBehavior.translucent,
                  metaData: VideoSidebarRowHitTag(owner: this, index: i),
                  child: _buildRow(
                    context,
                    cs,
                    m,
                    textStyle,
                    current:
                        !widget.chat.realtime && videoLiveChatIsCurrent(m, pos),
                    gamepadSelected:
                        _gamepadSelecting &&
                        (_gamepadSelectedId == null
                            ? i == 0
                            : m.id == _gamepadSelectedId),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    if (status != LiveChatStatus.failed) return list;
    // 已有消息但后续页取失败：列表照常显示，顶上给一条可重试的提示。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildFailedBanner(cs),
        Expanded(child: list),
      ],
    );
  }

  /// The shown message [index] rows above the newest one.
  LiveChatEntry _rowAt(int index, int shown) =>
      widget.chat.messages[shown - 1 - index];

  /// Where [id] is now, counted from the newest of [shown] messages.
  int? _indexOfRow(String id, int shown) {
    for (int i = 0; i < shown; i++) {
      if (_rowAt(i, shown).id == id) return i;
    }
    return null;
  }

  /// Where the gamepad cursor is. A pinned message that moderation removed
  /// leaves the cursor at its old place.
  int _gamepadIndex(int shown) {
    final String? id = _gamepadSelectedId;
    if (id == null) return 0;
    return _indexOfRow(id, shown) ?? math.min(_gamepadSelectedIndex, shown - 1);
  }

  /// Puts the cursor [index] rows above the newest message: on the newest one
  /// the list follows again, anywhere else it is held.
  void _selectRow(int index, int shown) {
    // The rebuild that follows sets this again if the new row is built; a row
    // left over from the previous cursor must not be scrolled to.
    _gamepadRow = null;
    if (index <= 0) {
      _gamepadSelectedIndex = 0;
      _resumeFollow();
      return;
    }
    _gamepadSelectedIndex = index;
    _gamepadSelectedId = _rowAt(index, shown).id;
    _holdList();
  }

  /// Keeps a pinned cursor on a message that still exists.
  void _keepGamepadSelection() {
    if (_gamepadSelectedId == null) return;
    final int shown = _layoutKey().shown;
    if (shown <= 0) {
      _resumeFollow();
      return;
    }
    _selectRow(_gamepadIndex(shown), shown);
  }

  void _onGamepadEnter() {
    if (!mounted) return;
    // The cursor starts on the newest message, which needs no row yet: in a
    // chat that is still empty it lands on the first one to arrive.
    setState(() {
      _gamepadSelecting = true;
      _selectRow(0, _layoutKey().shown);
    });
    _revealGamepadRow();
  }

  void _onGamepadExit() {
    if (!mounted || !_gamepadSelecting) return;
    setState(() {
      _gamepadSelecting = false;
      _gamepadSelectedId = null;
    });
  }

  bool _onGamepadSelectAtGlobalPosition(Offset globalPos) {
    if (!mounted) return false;
    final int shown = _layoutKey().shown;
    if (shown <= 0) return false;
    final int? hitRow = hitTestVideoSidebarRowIndex(
      owner: this,
      globalPos: globalPos,
      viewId: View.maybeOf(context)?.viewId,
    );
    final String? id = hitRow == null ? null : _rowIds[hitRow];
    final int? index = id == null ? null : _indexOfRow(id, shown);
    if (index == null) return false;
    if (_gamepadSelecting && index == _gamepadIndex(shown)) return false;
    setState(() {
      _gamepadSelecting = true;
      _selectRow(index, shown);
    });
    return true;
  }

  bool _onGamepadMove(int delta) {
    if (!mounted) return false;
    final int shown = _layoutKey().shown;
    if (shown <= 0) return false;
    // The list is reversed (index 0 = newest/bottom), so D-pad Up moves
    // toward older messages (higher index) and Down toward newer messages.
    final int next = (_gamepadIndex(shown) - delta).clamp(0, shown - 1);
    setState(() {
      _gamepadSelecting = true;
      _selectRow(next, shown);
    });
    _revealGamepadRow();
    return true;
  }

  bool _onGamepadPage(int delta) => _onGamepadMove(delta.sign * 5);

  bool _onGamepadActivate() => _onGamepadSecondaryAction();

  bool _onGamepadSecondaryAction() {
    if (!mounted) return false;
    final int shown = _layoutKey().shown;
    if (shown <= 0) return false;
    final LiveChatEntry m = _rowAt(_gamepadIndex(shown), shown);
    if (m.text.trim().isEmpty) return false;
    final RenderObject? ro = _textKeys[m.id]?.currentContext
        ?.findRenderObject();
    final Rect anchor = ro is RenderBox && ro.hasSize && ro.attached
        ? ro.localToGlobal(Offset.zero) & ro.size
        : const Rect.fromLTWH(0, 0, 1, 1);
    // The first character that can be looked up: not a space, and not an emote,
    // which a tap does not look up either.
    final SubtitleTranscriptSpanMap? line = ro is RenderParagraph
        ? SubtitleTranscriptSpanMap.of(ro.text)
        : null;
    int offset = line == null ? 0 : _messageStart(line, m);
    int grapheme = 0;
    for (final String ch in m.text.characters) {
      if (ch.trim().isNotEmpty && !(line?.isPicture(offset) ?? false)) {
        widget.onLookup(m, grapheme, anchor);
        return true;
      }
      offset += ch.length;
      grapheme++;
    }
    return false;
  }

  /// Brings the cursor's row into view. The newest row is where the list rests
  /// while following, so the list goes there even if that row is not built yet.
  void _revealGamepadRow() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_gamepadSelecting) return;
      if (_gamepadSelectedId == null) {
        if (_scroll.hasClients && _scroll.offset > 0) {
          _scroll.animateTo(
            0,
            duration: fushiMotionDuration(context, FushiMotion.short),
            curve: FushiMotion.standard,
          );
        }
        return;
      }
      final BuildContext? row = _gamepadRow;
      if (row != null && row.mounted) {
        FushiFocusScroll.ensureVisible(
          row,
          duration: fushiMotionDuration(context, FushiMotion.short),
          alignment: 0.5,
        );
      }
    });
  }

  Widget _buildRow(
    BuildContext context,
    ColorScheme cs,
    LiveChatEntry m,
    TextStyle baseStyle, {
    required bool current,
    bool gamepadSelected = false,
  }) {
    if (VideoDiagLog.instance.enabled) VideoChatLoad.rows++;
    final GlobalKey textKey = _textKeys.putIfAbsent(m.id, GlobalKey.new);
    _keyedMessages[m.id] = m;
    final Color textColor = SubtitleTranscriptRow.textColorOf(
      context,
      cs,
      selected: current,
    );
    final Color secondary = SubtitleTranscriptRow.secondaryColorOf(
      context,
      cs,
      selected: current,
    );
    final RichLiveChatEntry? rich = m is RichLiveChatEntry ? m : null;
    final Widget messageRow = KeyedSubtree(
      key: ValueKey<String>('video-live-chat-row-${m.id}'),
      child: Builder(
        builder: (BuildContext row) {
          if (gamepadSelected) _gamepadRow = row;
          return DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: gamepadSelected
                ? BoxDecoration(
                    border: Border.all(
                      color: current ? cs.onPrimaryContainer : cs.primary,
                      width: 2,
                    ),
                    borderRadius: BorderRadius.circular(8),
                  )
                : const BoxDecoration(),
            child: widget.chat.realtime
                ? SubtitleTranscriptRow(
                    colorScheme: cs,
                    selected: current,
                    dense: true,
                    text: _buildLiveLine(
                      cs,
                      m,
                      rich,
                      baseStyle.copyWith(color: textColor),
                      secondary,
                      textKey,
                    ),
                  )
                : SubtitleTranscriptRow(
                    colorScheme: cs,
                    selected: current,
                    leading: Text(
                      formatCueTimestamp(m.offsetMs),
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(
                        color: secondary,
                        fontSize: widget.fontSize - 2,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                      ),
                    ),
                    text: _buildReplayText(
                      cs,
                      m,
                      rich,
                      baseStyle.copyWith(color: textColor),
                      secondary,
                      textKey,
                    ),
                  ),
          );
        },
      ),
    );
    if (rich == null || !rich.followsGap) return messageRow;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[_buildGapMarker(cs, m.id), messageRow],
    );
  }

  /// A live chat line as Twitch draws it, "20:25 name: message" in one paragraph.
  /// The time is left out when the source does not say it. A badge has no text
  /// form, so none is shown until it has an image.
  Widget _buildLiveLine(
    ColorScheme cs,
    LiveChatEntry m,
    RichLiveChatEntry? rich,
    TextStyle style,
    Color secondary,
    GlobalKey textKey,
  ) {
    final String name = widget.showAuthor ? m.author : '';
    final String? amount = m.paidAmount;
    final int? argb = rich?.authorArgb;
    final TextSpan? sender = name.isEmpty && amount == null
        ? null
        : TextSpan(
            style: const TextStyle(fontWeight: FontWeight.w700),
            children: <InlineSpan>[
              if (name.isNotEmpty)
                TextSpan(
                  text: name,
                  style: argb == null
                      ? null
                      : TextStyle(color: _nameColor(argb)),
                ),
              if (name.isNotEmpty && amount != null) const TextSpan(text: ' '),
              if (amount != null)
                TextSpan(
                  text: amount,
                  style: TextStyle(color: cs.tertiary),
                ),
              TextSpan(
                text: name.isEmpty ? ' ' : ': ',
                style: const TextStyle(fontWeight: FontWeight.w400),
              ),
            ],
          );
    final DateTime? receivedAt = rich?.receivedAt;
    // Both are text before the message, never part of what is looked up.
    final TextSpan? leading = receivedAt == null
        ? sender
        : TextSpan(
            children: <InlineSpan>[
              TextSpan(
                text: '${liveChatClockTime(receivedAt)} ',
                style: TextStyle(
                  color: secondary,
                  fontSize: widget.fontSize - 2,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
              ?sender,
            ],
          );
    final Widget line = m.text.isEmpty
        ? Text.rich(leading ?? const TextSpan(), style: style)
        : _buildMessageText(cs, m, rich, style, textKey, leading: leading);
    if (rich == null || rich.reply.isEmpty) return line;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          rich.reply,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: secondary, fontSize: widget.fontSize - 2),
        ),
        line,
      ],
    );
  }

  /// The text column of a replay row: author and amount, reply, message.
  Widget _buildReplayText(
    ColorScheme cs,
    LiveChatEntry m,
    RichLiveChatEntry? rich,
    TextStyle style,
    Color secondary,
    GlobalKey textKey,
  ) {
    final String? amount = m.paidAmount;
    final bool showMeta =
        (widget.showAuthor && m.author.isNotEmpty) || amount != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (showMeta)
          Text.rich(
            TextSpan(
              children: <InlineSpan>[
                if (widget.showAuthor && m.author.isNotEmpty)
                  TextSpan(
                    text: m.author,
                    style: rich?.authorArgb == null
                        ? null
                        : TextStyle(color: _nameColor(rich!.authorArgb!)),
                  ),
                if (widget.showAuthor && m.author.isNotEmpty && amount != null)
                  const TextSpan(text: '  '),
                if (amount != null)
                  TextSpan(
                    text: amount,
                    style: TextStyle(
                      color: cs.tertiary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: secondary,
              fontSize: widget.fontSize - 2,
              fontWeight: FontWeight.w600,
            ),
          ),
        if (rich != null && rich.reply.isNotEmpty)
          Text(rich.reply, maxLines: 1, overflow: TextOverflow.ellipsis),
        if (m.text.isNotEmpty) _buildMessageText(cs, m, rich, style, textKey),
      ],
    );
  }

  /// The message itself, with its lookup and range selection.
  Widget _buildMessageText(
    ColorScheme cs,
    LiveChatEntry m,
    RichLiveChatEntry? rich,
    TextStyle style,
    GlobalKey textKey, {
    InlineSpan? leading,
  }) => SubtitleTranscriptText(
    text: m.text,
    leading: leading,
    style: style,
    textKey: textKey,
    richSpan: rich == null ? null : _messageSpan(m.id, rich.runs, cs.primary),
    lookupHighlight: _first?.message.id == m.id && _last != null
        ? (
            start: math.min(_first!.graphemeIndex, _last!.graphemeIndex),
            count: (_first!.graphemeIndex - _last!.graphemeIndex).abs() + 1,
          )
        : widget.lookupHighlightOf?.call(m),
    onLookup: (int index, Rect rect) => widget.onLookup(m, index, rect),
  );

  /// The [runs] of message [id]: emotes as pictures, the rest as text.
  InlineSpan _messageSpan(String id, List<LiveChatRun> runs, Color accent) {
    final double textSize = widget.fontSize;
    final int decodeHeight = _emoteDecodeHeight;
    final _MessageSpan? kept = _spans[id];
    if (kept != null &&
        identical(kept.runs, runs) &&
        kept.accent == accent &&
        kept.textSize == textSize &&
        kept.decodeHeight == decodeHeight) {
      return kept.span;
    }
    final TextStyle marked = TextStyle(
      color: accent,
      fontWeight: FontWeight.w600,
    );
    final InlineSpan span = TextSpan(
      children: <InlineSpan>[
        for (final LiveChatRun run in runs)
          if (run.emote case final LiveChatEmote emote
              when !_emotes.hasFailed(emote.url))
            liveChatEmoteSpan(
              emote,
              source: run.text,
              textSize: textSize,
              decodeHeight: decodeHeight,
              store: _emotes,
              onFailed: _onEmoteFailed,
            )
          else
            TextSpan(text: run.text, style: run.emphasized ? marked : null),
      ],
    );
    _spans[id] = (
      runs: runs,
      accent: accent,
      textSize: textSize,
      decodeHeight: decodeHeight,
      span: span,
    );
    return span;
  }

  /// Shows the emote at [url] by its name in the messages that have it. Later ones
  /// ask for it again once the store does.
  void _onEmoteFailed(String url) {
    if (!mounted) return;
    setState(() {
      _spans.removeWhere(
        (String _, _MessageSpan kept) =>
            kept.runs.any((LiveChatRun run) => run.emote?.url == url),
      );
    });
  }

  /// One quiet line where messages may be missing, at their place in the chat.
  Widget _buildGapMarker(ColorScheme cs, String messageId) => Padding(
    key: ValueKey<String>('video-live-chat-gap-$messageId'),
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
    child: Text(
      t.video_live_chat_gap,
      textAlign: TextAlign.center,
      style: TextStyle(
        color: cs.onSurfaceVariant,
        fontSize: widget.fontSize - 2,
      ),
    ),
  );

  Widget _buildJumpToNow(BuildContext context) {
    final bool show = !_following;
    return Positioned(
      left: 0,
      right: 0,
      bottom: 12 + _listBottomInset,
      child: IgnorePointer(
        ignoring: !show,
        child: AnimatedSlide(
          offset: show ? Offset.zero : const Offset(0, 0.6),
          duration: fushiMotionDuration(context, FushiMotion.short),
          curve: FushiMotion.enter,
          child: AnimatedOpacity(
            opacity: show ? 1 : 0,
            duration: fushiMotionDuration(context, FushiMotion.short),
            curve: FushiMotion.standard,
            child: Center(
              child: FushiPressScale(
                child: FushiFilledButton.tonalIcon(
                  key: const ValueKey<String>('video-live-chat-jump-to-now'),
                  onPressed: _jumpToNow,
                  icon: const FushiIcon(FushiIcons.arrowDown),
                  label: Text(t.video_live_chat_jump_to_now),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// What fills the panel in place of messages: centred while it fits, scrolled
  /// when the panel is too short for it, as beside the player in a small
  /// landscape window or with large text.
  Widget _buildPlaceholder(List<Widget> children) => Center(
    child: SingleChildScrollView(
      primary: false,
      padding: const EdgeInsets.all(24),
      child: Column(mainAxisSize: MainAxisSize.min, children: children),
    ),
  );

  Widget _buildHint(ColorScheme cs, String text, {required bool loading}) =>
      _buildPlaceholder(<Widget>[
        if (loading) ...<Widget>[
          const FushiCircularProgressIndicator(),
          const SizedBox(height: 16),
        ],
        Text(
          text,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: cs.onSurfaceVariant,
            fontSize: widget.fontSize,
          ),
        ),
      ]);

  /// The wording of a [LiveChatNotice]. The switch is exhaustive: a notice added without its
  /// text does not compile.
  String _noticeText(LiveChatNotice notice) => switch (notice) {
    LiveChatNotice.connecting => t.video_live_chat_connecting,
    LiveChatNotice.reconnecting => t.video_live_chat_reconnecting,
    LiveChatNotice.failed => t.video_live_chat_connect_failed,
    LiveChatNotice.timedOut => t.video_live_chat_timed_out,
    LiveChatNotice.connectionStopped => t.video_live_chat_stopped,
    LiveChatNotice.signedOut => t.video_live_chat_signed_out,
    LiveChatNotice.accessRejected => t.video_live_chat_access_rejected,
    LiveChatNotice.scopeMissing => t.video_live_chat_scope_missing,
  };

  String get _signInLabel => widget.chat.notice == LiveChatNotice.signedOut
      ? t.video_live_chat_sign_in
      : t.video_live_chat_sign_in_again;

  Widget _buildFailed(ColorScheme cs) {
    final String message = widget.chat.realtime
        ? _noticeText(widget.chat.notice ?? LiveChatNotice.failed)
        : t.video_live_chat_failed;
    final VoidCallback? onReSignIn = widget.chat.needsReSignIn
        ? widget.chat.onReSignIn
        : null;
    return _buildPlaceholder(<Widget>[
      Text(
        message,
        textAlign: TextAlign.center,
        style: TextStyle(color: cs.onSurfaceVariant, fontSize: widget.fontSize),
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.center,
        children: <Widget>[
          if (onReSignIn != null)
            FushiPressScale(
              child: FushiFilledButton(
                key: const ValueKey<String>('video-live-chat-resign-in'),
                onPressed: onReSignIn,
                child: Text(_signInLabel),
              ),
            ),
          if (!widget.chat.needsReSignIn)
            FushiPressScale(
              child: FushiFilledButton.tonal(
                key: const ValueKey<String>('video-live-chat-retry'),
                onPressed: widget.chat.retry,
                child: Text(t.retry),
              ),
            ),
        ],
      ),
    ]);
  }

  Widget _buildFailedBanner(ColorScheme cs) {
    final String message = widget.chat.realtime
        ? _noticeText(widget.chat.notice ?? LiveChatNotice.failed)
        : t.video_live_chat_failed;
    final VoidCallback? onReSignIn = widget.chat.needsReSignIn
        ? widget.chat.onReSignIn
        : null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 8, 6),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                color: cs.onSurfaceVariant,
                fontSize: widget.fontSize - 1,
              ),
            ),
          ),
          if (onReSignIn != null)
            FushiTextButton(
              key: const ValueKey<String>('video-live-chat-resign-in'),
              onPressed: onReSignIn,
              child: Text(_signInLabel),
            )
          else
            FushiTextButton(
              key: const ValueKey<String>('video-live-chat-retry'),
              onPressed: widget.chat.retry,
              child: Text(t.retry),
            ),
        ],
      ),
    );
  }
}
