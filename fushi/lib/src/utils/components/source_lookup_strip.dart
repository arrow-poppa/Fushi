/// Collapse / expand control around the source text above lookup results (the
/// sentence the lookup came from: screen OCR, text selected in another app, the
/// dictionary page's source text).
///
/// Fork feature layered on upstream's source region: upstream bounds the source
/// text and scrolls it in its own viewport ([BoundedSourceLookupViewport]); this
/// strip only adds a toggle that folds it to a one-line preview, by hand or by
/// default (`lookup_source_text_collapsed`). While expanded it shows the
/// upstream region ([expanded]) unchanged.
///
/// Layout-only: it draws one design-system icon button ([FushiIconButton]) and a
/// text preview, and has no Material / Cupertino branch of its own.
library;

import 'package:material_ui/material_ui.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/utils/components/fushi_design_tokens.dart';
import 'package:fushi/src/utils/components/fushi_icon_button.dart';
import 'package:fushi/src/utils/components/fushi_motion_tokens.dart';
import 'package:fushi/src/utils/fushi_icons.dart';

class SourceLookupStrip extends StatelessWidget {
  const SourceLookupStrip({
    required this.text,
    required this.collapsed,
    required this.onToggleCollapsed,
    required this.expanded,
    super.key,
  });

  /// The source text, shown on one line while [collapsed].
  final String text;
  final bool collapsed;
  final VoidCallback onToggleCollapsed;

  /// The tappable source region shown while expanded (upstream's bounded,
  /// independently scrolling viewport).
  final Widget expanded;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Duration duration = fushiMotionDuration(context, FushiMotion.medium);
    final Widget toggle = SizedBox(
      width: 40,
      height: 36,
      child: FushiIconButton(
        key: const ValueKey<String>('source_lookup_strip_toggle'),
        icon: collapsed ? FushiIcons.expandMore : FushiIcons.expandLess,
        enabledColor: FushiDesignTokens.of(context).surfaces.onVariant,
        size: 20,
        tooltip: t.lookup_source_text_toggle,
        padding: EdgeInsets.zero,
        onTap: onToggleCollapsed,
      ),
    );
    final Widget body = collapsed
        ? Semantics(
            button: true,
            label: t.lookup_source_text_toggle,
            child: GestureDetector(
              key: const ValueKey<String>('source_lookup_strip_preview'),
              behavior: HitTestBehavior.opaque,
              onTap: onToggleCollapsed,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 0, 4),
                child: Text(
                  text.trim().replaceAll(RegExp(r'\s+'), ' '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          )
        : expanded;
    return ClipRect(
      child: AnimatedSize(
        duration: duration,
        curve: FushiMotion.standard,
        alignment: Alignment.topCenter,
        child: Row(
          crossAxisAlignment: collapsed
              ? CrossAxisAlignment.center
              : CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(child: body),
            toggle,
          ],
        ),
      ),
    );
  }
}
