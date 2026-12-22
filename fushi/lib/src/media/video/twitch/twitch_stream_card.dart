import 'package:fushi/src/utils/components/fushi_hover_lift.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi/src/utils/components/fushi_press_scale.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_chips.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:intl/intl.dart' show NumberFormat;
import 'package:material_ui/material_ui.dart';

import 'package:fushi/src/media/video/twitch/twitch_languages.dart';

class TwitchLanguageFilters extends StatelessWidget {
  const TwitchLanguageFilters({
    super.key,
    required this.selected,
    required this.onChanged,
  });
  final Set<String> selected;
  final ValueChanged<Set<String>> onChanged;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    child: Row(
      children: [
        FushiFilterChip(
          label: const Text('All languages'),
          selected: selected.isEmpty,
          onSelected: (_) => onChanged({}),
        ),
        for (final lang in kTwitchFeedLanguages)
          Padding(
            padding: const EdgeInsets.only(left: 6),
            child: FushiFilterChip(
              key: ValueKey('twitch-language-${lang.code}'),
              label: Text(lang.name),
              selected: selected.contains(lang.code),
              onSelected: (bool value) => onChanged(
                value
                    ? {...selected, lang.code}
                    : (Set.of(selected)..remove(lang.code)),
              ),
            ),
          ),
      ],
    ),
  );
}

String _elapsed(DateTime? start) {
  if (start == null) return '';
  final Duration elapsed = DateTime.now().difference(start);
  if (elapsed.isNegative) return '';
  return '${elapsed.inHours}:${elapsed.inMinutes.remainder(60).toString().padLeft(2, '0')}';
}

class TwitchThumbnail extends StatelessWidget {
  const TwitchThumbnail({super.key, required this.source, this.placeholder});
  final Widget? placeholder;
  final String Function(int width, int height) source;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final double dpr = MediaQuery.devicePixelRatioOf(context);
      final int width = (bounds.maxWidth * dpr).ceil().clamp(1, 960);
      final int height = (bounds.maxHeight * dpr).ceil().clamp(1, 720);
      final String url = source(width, height);
      final Uri? uri = Uri.tryParse(url);
      final Widget fallback =
          placeholder ??
          ColoredBox(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
          );
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        return fallback;
      }
      return Image.network(
        url,
        cacheWidth: width,
        cacheHeight: height,
        fit: BoxFit.cover,
        excludeFromSemantics: true,
        frameBuilder: placeholder == null
            ? null
            : (_, child, frame, _) => frame == null ? fallback : child,
        errorBuilder: (_, _, _) => fallback,
      );
    },
  );
}

class TwitchStreamCard extends StatelessWidget {
  const TwitchStreamCard({
    super.key,
    required this.stream,
    required this.onPlay,
    required this.onProfile,
    this.profile,
  });
  final TwitchStream stream;
  final TwitchUser? profile;
  final VoidCallback onPlay, onProfile;
  static const Color liveRed = Color(0xffed101a);

  Widget _preview(BuildContext context) {
    final viewers = NumberFormat.compact(
      locale: Localizations.localeOf(context).languageCode,
    ).format(stream.viewerCount);
    final duration = _elapsed(stream.startedAt);
    return FushiPressScale(
      child: FushiHoverLift(
        builder: (context, hovering) => FushiPlainButton(
          onPressed: onPlay,
          borderRadius: BorderRadius.circular(4),
          semanticLabel:
              'Play ${stream.userName}, LIVE, ${stream.viewerCount} viewers${duration.isEmpty ? '' : ', $duration'}',
          child: ExcludeSemantics(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    TwitchThumbnail(source: stream.thumbnail),
                    const DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.transparent, Color(0xb3000000)],
                          stops: [0.45, 1],
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(4),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.bottomLeft,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const SizedBox.square(
                              dimension: 8,
                              child: DecoratedBox(
                                key: ValueKey('twitch-live-dot'),
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: liveRed,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              viewers,
                              style: Theme.of(context).textTheme.labelSmall
                                  ?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: Colors.white,
                                    height: 1.1,
                                  ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _avatar(BuildContext context) {
    final theme = Theme.of(context);
    return ExcludeSemantics(
      child: ClipOval(
        child: SizedBox.square(
          dimension: 17,
          child: TwitchThumbnail(
            source: (_, _) => profile?.profileImageUrl ?? '',
            placeholder: ColoredBox(
              color: theme.colorScheme.secondaryContainer,
              child: Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    stream.userName.isEmpty
                        ? '?'
                        : stream.userName.characters.first.toUpperCase(),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSecondaryContainer,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _pill(ThemeData theme, String tag) => DecoratedBox(
    decoration: BoxDecoration(
      color: theme.colorScheme.onSurface.withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(20),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      child: Text(
        tag,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.labelSmall?.copyWith(
          height: 1.12,
          fontWeight: FontWeight.w700,
          letterSpacing: 0,
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final language = stream.language.isEmpty
        ? ''
        : twitchLanguageName(stream.language);
    final topics = stream.tags
        .where((t) => t.isNotEmpty && t.toLowerCase() != language.toLowerCase())
        .toSet()
        .take(3);
    final tags = [if (language.isNotEmpty) language, ...topics];
    final line = theme.textTheme.bodyMedium?.copyWith(
      height: 1.25,
      letterSpacing: 0,
    );
    return _StreamHighlight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(flex: 33, child: _preview(context)),
          const SizedBox(width: 4),
          Expanded(
            flex: 67,
            child: FushiPlainButton(
              borderRadius: BorderRadius.circular(4),
              onPressed: onProfile,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _avatar(context),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          stream.userName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                            height: 1.25,
                          ),
                        ),
                      ),
                      if (profile?.broadcasterType == 'partner') ...[
                        const SizedBox(width: 4),
                        const FushiIcon(
                          FushiIcons.verified,
                          size: 14,
                          fill: 1,
                          color: Color(0xffa970ff),
                          semanticLabel: 'Partner',
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    stream.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: line,
                  ),
                  if (stream.gameName.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      stream.gameName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: line,
                    ),
                  ],
                  if (tags.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final tag in tags)
                            Padding(
                              padding: const EdgeInsets.only(right: 4),
                              child: _pill(theme, tag),
                            ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Highlight the actual focus or hover target. Shared-stream participants
/// are not present in the Helix stream listing.
class _StreamHighlight extends StatefulWidget {
  const _StreamHighlight({required this.child});
  final Widget child;
  @override
  State<_StreamHighlight> createState() => _StreamHighlightState();
}

class _StreamHighlightState extends State<_StreamHighlight> {
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final active = _focused || _hovered;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Focus(
        canRequestFocus: false,
        onFocusChange: (value) => setState(() => _focused = value),
        child: ColoredBox(
          color: active
              ? Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.10)
              : Colors.transparent,
          child: Stack(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 15,
                  vertical: 8,
                ),
                child: widget.child,
              ),
              if (active)
                const Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: 4,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Color(0xff772ce8),
                          Color(0xff00b394),
                          Color(0xff2376ff),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
