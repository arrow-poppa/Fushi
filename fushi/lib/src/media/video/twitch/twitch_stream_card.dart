import 'package:fushi/src/utils/components/fushi_hover_lift.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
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
  const TwitchThumbnail({super.key, required this.source});
  final String Function(int width, int height) source;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final double dpr = MediaQuery.devicePixelRatioOf(context);
      final int width = (bounds.maxWidth * dpr).ceil().clamp(1, 960);
      final int height = (bounds.maxHeight * dpr).ceil().clamp(1, 720);
      final String url = source(width, height);
      final Uri? uri = Uri.tryParse(url);
      final Widget fallback = ColoredBox(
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
  });
  final TwitchStream stream;
  final VoidCallback onPlay, onProfile;
  static const Color liveRed = Color(0xffd50922);

  Widget _caption(String label, {Color color = const Color(0xc0000000)}) =>
      DecoratedBox(
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final String viewers = NumberFormat.compact(
      locale: Localizations.localeOf(context).languageCode,
    ).format(stream.viewerCount);
    final String duration = _elapsed(stream.startedAt);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        RepaintBoundary(
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: FushiPressScale(
              child: FushiHoverLift(
                builder: (context, hovering) => FushiCard(
                  padding: EdgeInsets.zero,
                  pressScale: false,
                  onTap: onPlay,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      TwitchThumbnail(source: stream.thumbnail),
                      Positioned(
                        top: 8,
                        left: 8,
                        child: _caption('LIVE', color: liveRed),
                      ),
                      if (duration.isNotEmpty)
                        Positioned(top: 8, right: 8, child: _caption(duration)),
                      Positioned(
                        bottom: 8,
                        left: 8,
                        child: Semantics(
                          label: '${stream.viewerCount} viewers',
                          child: _caption('$viewers viewers'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        FushiListItem(
          title: Text(stream.userName),
          onTap: onProfile,
          subtitle: Text(stream.title),
          titleMaxLines: 1,
          subtitleMaxLines: 2,
          trailing: Text(stream.language.toUpperCase()),
        ),
        Text(
          [
            if (stream.gameName.isNotEmpty) stream.gameName,
            ...stream.tags.take(3),
          ].join(' · '),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}
