import 'package:fushi/src/media/video/video_chrome_colors.dart';
import 'package:fushi/src/media/video/video_live_stats.dart';
import 'package:fushi/src/utils/components/fushi_design_tokens.dart';
import 'package:material_ui/material_ui.dart';

/// The live statistics over the picture: a small dark card at the top start.
///
/// It draws what it is given and takes no taps, so a tap on it reaches the
/// player like anywhere else on the picture. On a strip too small for all the
/// lines the whole card is scaled down: a list to scroll would need the taps.
///
/// Part of the picture and not a control, so it looks the same in both design
/// systems, like the subtitles.
class VideoLiveStatsOverlay extends StatelessWidget {
  const VideoLiveStatsOverlay({
    required this.view,
    this.margin = const EdgeInsets.all(8),
    super.key,
  });

  final VideoLiveStatsView view;

  /// Room to keep from the edges of the picture, beyond a cutout at the sides.
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final EdgeInsets padding = MediaQuery.paddingOf(context);
    return IgnorePointer(
      child: Padding(
        padding: EdgeInsets.only(
          left: padding.left,
          right: padding.right,
        ).add(margin),
        child: Align(
          alignment: AlignmentDirectional.topStart,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: AlignmentDirectional.topStart,
            child: _card(context),
          ),
        ),
      ),
    );
  }

  Widget _card(BuildContext context) {
    final TextStyle? value = Theme.of(context).textTheme.labelSmall?.copyWith(
      color: videoChromeNeutralForeground,
      // Digits of one width, so the lines stand still while they count.
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );
    final TextStyle? label = value?.copyWith(
      color: videoChromeNeutralForeground.withValues(alpha: 0.7),
    );
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: Color(0xA6000000),
        borderRadius: FushiBorderRadius.chip,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          children: <TableRow>[
            for (final ({String label, String value}) row in view.rows)
              TableRow(
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsetsDirectional.only(end: 12),
                    child: Text(row.label, maxLines: 1, style: label),
                  ),
                  Text(
                    row.value,
                    maxLines: 1,
                    textAlign: TextAlign.end,
                    style: value,
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
