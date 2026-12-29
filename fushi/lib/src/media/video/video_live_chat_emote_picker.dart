import 'dart:async';
import 'dart:math' as math;

import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_emote.dart';
import 'package:fushi/src/media/video/video_live_chat_emote_store.dart';
import 'package:fushi/src/utils/components/fushi_design_tokens.dart';
import 'package:fushi/src/utils/components/fushi_press_scale.dart';
import 'package:fushi/src/utils/components/fushi_staggered_entrance.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_chips.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_feedback.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_inputs.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi/src/utils/misc/platform_utils.dart';
import 'package:material_ui/material_ui.dart';

final RegExp _space = RegExp(r'\s');

/// [current] with [emoteName] in place of the selection, or at the end when there is
/// none. A chat finds an emote by a whole word, so there is a space on both sides of
/// it; one that is there already is used. The cursor is where the next word goes.
TextEditingValue insertLiveChatEmote(
  TextEditingValue current,
  String emoteName,
) {
  final String text = current.text;
  final TextSelection selection = current.selection;
  final bool placed = selection.isValid && selection.end <= text.length;
  final String before = text.substring(0, placed ? selection.start : null);
  final String after = placed ? text.substring(selection.end) : '';
  final bool spaceBefore =
      before.isEmpty || _space.hasMatch(before[before.length - 1]);
  final bool spaceAfter = after.startsWith(_space);
  final String head =
      '$before${spaceBefore ? '' : ' '}$emoteName${spaceAfter ? '' : ' '}';
  return TextEditingValue(
    text: '$head$after',
    selection: TextSelection.collapsed(
      offset: head.length + (spaceAfter ? 1 : 0),
    ),
  );
}

/// The first of [emotes] for each name. A tap writes the name, so another emote with it
/// would write the same, and its tile is found by the name, too.
List<LiveChatEmote> _oncePerName(Iterable<LiveChatEmote> emotes) {
  final Set<String> names = <String>{};
  return <LiveChatEmote>[
    for (final LiveChatEmote emote in emotes)
      if (names.add(emote.name)) emote,
  ];
}

/// The face on the button that opens the picker, drawn like the app's other icons: a
/// line of 1.75 in a box of 24, in the size and colour of the [IconTheme]. The icon
/// font has no such glyph. Every design system shows the same one.
class LiveChatEmoteIcon extends StatelessWidget {
  const LiveChatEmoteIcon({super.key});

  @override
  Widget build(BuildContext context) {
    final IconThemeData theme = IconTheme.of(context);
    final Color color = theme.color ?? Theme.of(context).colorScheme.onSurface;
    return CustomPaint(
      size: Size.square(theme.size ?? 24),
      painter: _FacePainter(
        color.withValues(alpha: color.a * (theme.opacity ?? 1)),
      ),
    );
  }
}

class _FacePainter extends CustomPainter {
  const _FacePainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 24, size.height / 24);
    final Paint line = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.75
      ..strokeCap = StrokeCap.round;
    final Paint dot = Paint()..color = color;
    const Offset center = Offset(12, 12);
    canvas
      ..drawCircle(center, 9, line)
      ..drawCircle(const Offset(8.75, 9.75), 1.25, dot)
      ..drawCircle(const Offset(15.25, 9.75), 1.25, dot)
      ..drawArc(
        Rect.fromCircle(center: center, radius: 4.75),
        math.pi / 9,
        math.pi * 7 / 9,
        false,
        line,
      );
  }

  @override
  bool shouldRepaint(_FacePainter oldDelegate) => oldDelegate.color != color;
}

/// The emotes of a chat to write with, under its composer: a search box, a chip for
/// each service and the emotes. Layout and content; what the design systems draw
/// differently is inside of the shared controls.
///
/// The pictures are the ones of the chat itself: the same [store], at the same
/// [decodeHeight], so an emote that is in both is decoded once and moves in step. Only
/// tiles on screen hold one, and closing the picker lets go of all of them.
///
/// It comes in as one piece. A screen of small pictures that each make an entrance of
/// their own would cost frames just when they are being decoded.
class LiveChatEmotePicker extends StatefulWidget {
  const LiveChatEmotePicker({
    required this.source,
    required this.store,
    required this.decodeHeight,
    required this.colorScheme,
    required this.background,
    required this.searchFocus,
    required this.onPick,
    this.headerScrolls = false,
    this.bottomInset = 0,
    super.key,
  });

  final LiveChatEmotePickerSource source;
  final LiveChatEmoteStore store;
  final int decodeHeight;
  final ColorScheme colorScheme;

  /// The colour behind this, for the header the emotes scroll under.
  final Color background;
  final FocusNode searchFocus;
  final ValueChanged<LiveChatEmote> onPick;

  /// Whether the search box and the chips scroll away with the emotes, for a screen
  /// that has no room to keep them.
  final bool headerScrolls;

  /// What the last row has to keep clear of.
  final double bottomInset;

  @override
  State<LiveChatEmotePicker> createState() => _LiveChatEmotePickerState();
}

class _LiveChatEmotePickerState extends State<LiveChatEmotePicker> {
  final TextEditingController _search = TextEditingController();
  final ScrollController _scroll = ScrollController();

  /// The [LiveChatEmoteGroup.name] of the chip that was tapped last.
  String? _group;

  /// What is searched for, in lower case; empty = nothing.
  String _query = '';

  @override
  void initState() {
    super.initState();
    _search.addListener(_onSearch);
    widget.source.addListener(_onSource);
    // It answers by notifying, which must not happen while this is built.
    scheduleMicrotask(() {
      if (mounted) widget.source.open();
    });
  }

  @override
  void didUpdateWidget(LiveChatEmotePicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.source, widget.source)) return;
    oldWidget.source.removeListener(_onSource);
    widget.source.addListener(_onSource);
    scheduleMicrotask(() {
      if (mounted) widget.source.open();
    });
  }

  @override
  void dispose() {
    widget.source.removeListener(_onSource);
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onSource() => setState(() {});

  void _onSearch() {
    final String query = _search.text.trim().toLowerCase();
    if (query == _query) return;
    setState(() => _query = query);
    _toTop();
  }

  void _select(String group) {
    if (group == _group) return;
    setState(() => _group = group);
    _toTop();
  }

  void _toTop() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _onFailed(String url) {
    if (mounted) setState(() {});
  }

  /// The emotes of every service with [_query] in their name, by service. A name that
  /// two services have is there for both.
  List<LiveChatEmoteSection> _matches(List<LiveChatEmoteGroup> groups) =>
      <LiveChatEmoteSection>[
        for (final LiveChatEmoteGroup group in groups)
          if (_oncePerName(<LiveChatEmote>[
                for (final LiveChatEmoteSection section in group.sections)
                  for (final LiveChatEmote emote in section.emotes)
                    if (emote.name.toLowerCase().contains(_query)) emote,
              ])
              case final List<LiveChatEmote> emotes when emotes.isNotEmpty)
            LiveChatEmoteSection(title: group.name, emotes: emotes),
      ];

  @override
  Widget build(BuildContext context) {
    final List<LiveChatEmoteGroup> groups = widget.source.groups;
    final bool searching = _query.isNotEmpty;
    final LiveChatEmoteGroup shown = groups.firstWhere(
      (LiveChatEmoteGroup group) => group.name == _group,
      orElse: () => groups.first,
    );
    final List<LiveChatEmoteSection> sections = searching
        ? _matches(groups)
        : shown.sections;
    final bool loading = searching
        ? groups.any((LiveChatEmoteGroup group) => group.loading)
        : shown.loading;
    final LiveChatEmoteNotice? notice = searching ? null : shown.notice;
    final Widget header = ColoredBox(
      color: widget.background,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
            child: _buildSearch(),
          ),
          if (!searching && groups.length > 1) _buildChips(groups, shown),
        ],
      ),
    );
    return RepaintBoundary(
      child: FushiEntranceScope(
        child: FushiStaggeredEntrance(
          index: 0,
          child: CustomScrollView(
            key: const ValueKey<String>('video-live-chat-emotes'),
            controller: _scroll,
            primary: false,
            // Every row outside of the picker is a row of pictures to decode.
            scrollCacheExtent: const ScrollCacheExtent.pixels(48),
            slivers: <Widget>[
              if (widget.headerScrolls)
                SliverToBoxAdapter(child: header)
              else
                PinnedHeaderSliver(child: header),
              if (notice != null)
                SliverToBoxAdapter(child: _buildNotice(notice)),
              for (final LiveChatEmoteSection section in sections) ...<Widget>[
                SliverToBoxAdapter(child: _buildTitle(section.title)),
                _buildEmotes(section.emotes),
              ],
              if (loading)
                const SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.all(16),
                    child: Center(
                      child: SizedBox.square(
                        dimension: 24,
                        child: FushiCircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  ),
                )
              else if (sections.isEmpty && notice == null)
                SliverToBoxAdapter(
                  child: _buildTitle(
                    searching
                        ? widget.source.text.noMatches
                        : widget.source.text.empty,
                  ),
                ),
              SliverToBoxAdapter(
                child: SizedBox(height: 8 + widget.bottomInset),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSearch() => FushiTextFieldControl(
    key: const ValueKey<String>('video-live-chat-emote-search'),
    controller: _search,
    focusNode: widget.searchFocus,
    textInputAction: TextInputAction.search,
    decoration: InputDecoration(
      hintText: t.search,
      prefixIcon: const FushiIcon(FushiIcons.search),
      suffixIcon: _query.isEmpty
          ? null
          : FushiIconButtonControl(
              key: const ValueKey<String>('video-live-chat-emote-search-clear'),
              tooltip: t.clear,
              icon: const FushiIcon(FushiIcons.close),
              onPressed: _search.clear,
            ),
    ),
  );

  Widget _buildChips(
    List<LiveChatEmoteGroup> groups,
    LiveChatEmoteGroup shown,
  ) => HorizontalDragScrollable(
    child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
      child: Row(
        spacing: 6,
        children: <Widget>[
          for (final LiveChatEmoteGroup group in groups)
            FushiChoiceChip(
              key: ValueKey<String>('video-live-chat-emotes-${group.name}'),
              label: Text(group.name),
              showCheckmark: false,
              selected: identical(group, shown),
              onSelected: (bool _) => _select(group.name),
            ),
        ],
      ),
    ),
  );

  Widget _buildTitle(String title) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
    child: Text(
      title,
      style: Theme.of(context).textTheme.labelMedium?.copyWith(
        color: widget.colorScheme.onSurfaceVariant,
      ),
    ),
  );

  Widget _buildNotice(LiveChatEmoteNotice notice) => Padding(
    key: const ValueKey<String>('video-live-chat-emotes-notice'),
    padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
    // One above the other: beside each other they do not fit a narrow side panel.
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          notice.text,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: widget.colorScheme.onSurfaceVariant,
          ),
        ),
        FushiTextButton(
          key: const ValueKey<String>('video-live-chat-emotes-notice-action'),
          onPressed: notice.onAction,
          child: Text(notice.action),
        ),
      ],
    ),
  );

  Widget _buildEmotes(List<LiveChatEmote> emotes) {
    final List<LiveChatEmote> tiles = _oncePerName(emotes);
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      sliver: SliverGrid.builder(
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 52,
        ),
        itemCount: tiles.length,
        itemBuilder: (BuildContext context, int index) =>
            _buildEmote(context, tiles[index]),
      ),
    );
  }

  Widget _buildEmote(BuildContext context, LiveChatEmote emote) => FushiTooltip(
    key: ValueKey<String>('video-live-chat-emote-${emote.name}'),
    message: emote.name,
    child: FushiPressScale(
      child: FushiPlainButton(
        borderRadius: FushiBorderRadius.control,
        onPressed: () => widget.onPick(emote),
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: widget.store.hasFailed(emote.url)
              ? Center(
                  child: Text(
                    emote.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: widget.colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              : LiveChatEmotePicture(
                  emote: emote,
                  label: emote.name,
                  decodeHeight: widget.decodeHeight,
                  store: widget.store,
                  onFailed: _onFailed,
                ),
        ),
      ),
    ),
  );
}
