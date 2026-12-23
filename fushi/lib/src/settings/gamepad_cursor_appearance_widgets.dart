import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/shortcuts/gamepad_cursor_controller.dart';
import 'package:fushi/src/shortcuts/gamepad_cursor_overlay.dart';
import 'package:fushi/src/shortcuts/gamepad_cursor_settings.dart';
import 'package:fushi/src/utils/adaptive/adaptive_platform.dart'
    show isCupertinoPlatform;
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_typography.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_feedback.dart'
    show FushiTooltip;
import 'package:fushi/src/utils/components/glass/fushi_glass_scope.dart'
    show fushiGlassFill;
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/components/settings_shared.dart';
import 'package:fushi/src/utils/fushi_icons.dart';

/// Split-background live preview card for virtual cursor customization.
/// Shows the exact cursor over both a light EPUB surface and a dark OLED surface
/// with a compact "Test click" button so press feedback can be verified live.
class GamepadCursorLivePreviewCard extends StatefulWidget {
  const GamepadCursorLivePreviewCard({
    super.key,
    required this.config,
    required this.title,
    required this.lightLabel,
    required this.darkLabel,
    required this.testClickLabel,
  });

  final GamepadCursorConfig config;
  final String title;
  final String lightLabel;
  final String darkLabel;
  final String testClickLabel;

  @override
  State<GamepadCursorLivePreviewCard> createState() =>
      _GamepadCursorLivePreviewCardState();
}

class _GamepadCursorLivePreviewCardState
    extends State<GamepadCursorLivePreviewCard> {
  final ValueNotifier<bool> _pressed = ValueNotifier<bool>(false);
  Timer? _releaseTimer;

  @override
  void dispose() {
    _releaseTimer?.cancel();
    _pressed.dispose();
    super.dispose();
  }

  void _triggerTapPreview() {
    _releaseTimer?.cancel();
    _pressed.value = true;
    _releaseTimer = Timer(const Duration(milliseconds: 280), () {
      if (mounted) _pressed.value = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final bool cupertino = isCupertinoPlatform(context);
    final ResolvedGamepadCursorVisuals visuals = resolveGamepadCursorVisuals(
      style: widget.config.style,
      sizeScale: widget.config.sizeScale,
      colorPreset: widget.config.colorPreset,
      opacity: widget.config.opacity,
      outline: widget.config.outline,
      clickAnimation: widget.config.clickAnimation,
      themePrimary: cs.primary,
    );

    final Widget previewArea = ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: SizedBox(
        height: 144,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Expanded(
                  child: _PreviewHalfSurface(
                    label: widget.lightLabel,
                    background: const Color(0xFFFAF8F3),
                    lineColor: const Color(0x221F2937),
                    labelColor: const Color(0xAA1F2937),
                    visuals: visuals,
                    pressedListenable: _pressed,
                  ),
                ),
                Expanded(
                  child: _PreviewHalfSurface(
                    label: widget.darkLabel,
                    background: const Color(0xFF0A0A0D),
                    lineColor: const Color(0x22FFFFFF),
                    labelColor: const Color(0xAAFFFFFF),
                    visuals: visuals,
                    pressedListenable: _pressed,
                  ),
                ),
              ],
            ),
            Positioned.fill(
              child: IgnorePointer(
                child: Align(
                  alignment: Alignment.center,
                  child: Container(
                    width: 1,
                    color: cs.outlineVariant.withValues(alpha: 0.5),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );

    final Widget header = Row(
      children: <Widget>[
        FushiIcon(
          FushiIcons.visibility,
          size: 18,
          color: cupertino
              ? CupertinoColors.secondaryLabel.resolveFrom(context)
              : cs.onSurfaceVariant,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            widget.title,
            style: theme.textTheme.labelLarge?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
        GestureDetector(
          onTapDown: (_) {
            _releaseTimer?.cancel();
            _pressed.value = true;
          },
          onTapUp: (_) {
            _releaseTimer = Timer(const Duration(milliseconds: 180), () {
              if (mounted) _pressed.value = false;
            });
          },
          onTapCancel: () {
            _releaseTimer?.cancel();
            _pressed.value = false;
          },
          child: Semantics(
            button: true,
            label: widget.testClickLabel,
            child: cupertino
                ? CupertinoButton(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    minimumSize: const Size(0, 32),
                    onPressed: _triggerTapPreview,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        FushiIcon(FushiIcons.touch, size: 15),
                        const SizedBox(width: 4),
                        Text(
                          widget.testClickLabel,
                          style: TextStyle(
                            fontSize: context.fushiType.bodySmall.fontSize,
                          ),
                        ),
                      ],
                    ),
                  )
                : OutlinedButton.icon(
                    onPressed: _triggerTapPreview,
                    icon: FushiIcon(FushiIcons.touch, size: 15),
                    label: Text(widget.testClickLabel),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                    ),
                  ),
          ),
        ),
      ],
    );

    final Widget content = Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[header, const SizedBox(height: 10), previewArea],
      ),
    );

    if (cupertino) {
      return DecoratedBox(
        decoration: BoxDecoration(
          color: fushiGlassFill(context),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: CupertinoColors.separator.resolveFrom(context),
          ),
        ),
        child: content,
      );
    }
    return Material(
      color: cs.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.55)),
      ),
      child: content,
    );
  }
}

class _PreviewHalfSurface extends StatelessWidget {
  const _PreviewHalfSurface({
    required this.label,
    required this.background,
    required this.lineColor,
    required this.labelColor,
    required this.visuals,
    required this.pressedListenable,
  });

  final String label;
  final Color background;
  final Color lineColor;
  final Color labelColor;
  final ResolvedGamepadCursorVisuals visuals;
  final ValueNotifier<bool> pressedListenable;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: background,
      child: Stack(
        alignment: Alignment.center,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Container(
                  height: 6,
                  decoration: BoxDecoration(
                    color: lineColor,
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
                FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: 0.78,
                  child: Container(
                    height: 6,
                    decoration: BoxDecoration(
                      color: lineColor,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                ),
                FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: 0.62,
                  child: Container(
                    height: 6,
                    decoration: BoxDecoration(
                      color: lineColor,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Opacity(
            opacity: visuals.opacity,
            child: SizedBox.square(
              dimension: visuals.boxSizeDp,
              child: CustomPaint(
                painter: GamepadCursorPainter(
                  visuals: visuals,
                  pressedListenable: pressedListenable,
                ),
              ),
            ),
          ),
          Positioned(
            left: 10,
            bottom: 8,
            child: Text(
              label,
              style: TextStyle(
                fontSize: context.fushiType.labelSmall.fontSize,
                fontWeight: FontWeight.w500,
                color: labelColor,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Returns the localized display label for a [GamepadCursorColorPreset].
String gamepadCursorColorLabel(GamepadCursorColorPreset preset) =>
    switch (preset) {
      GamepadCursorColorPreset.white => t.settings_gamepad_cursor_color_white,
      GamepadCursorColorPreset.theme => t.settings_gamepad_cursor_color_theme,
      GamepadCursorColorPreset.cyan => t.settings_gamepad_cursor_color_cyan,
      GamepadCursorColorPreset.yellow => t.settings_gamepad_cursor_color_yellow,
      GamepadCursorColorPreset.green => t.settings_gamepad_cursor_color_green,
      GamepadCursorColorPreset.coral => t.settings_gamepad_cursor_color_coral,
      GamepadCursorColorPreset.purple => t.settings_gamepad_cursor_color_purple,
      GamepadCursorColorPreset.obsidian =>
        t.settings_gamepad_cursor_color_obsidian,
    };

/// Adaptive color swatch row for the 8 high-contrast cursor color presets.
class GamepadCursorColorRow extends StatelessWidget {
  const GamepadCursorColorRow({
    super.key,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onSelected,
  });

  final String title;
  final String subtitle;
  final GamepadCursorColorPreset selected;
  final ValueChanged<GamepadCursorColorPreset> onSelected;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    return AdaptiveSettingsRow(
      title: title,
      subtitle: '$subtitle · ${gamepadCursorColorLabel(selected)}',
      icon: FushiIcons.outlineColor,
      showIcon: true,
      controlBelow: true,
      trailing: Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Wrap(
          spacing: 10,
          runSpacing: 10,
          children: <Widget>[
            for (final GamepadCursorColorPreset preset
                in GamepadCursorColorPreset.values)
              _ColorPresetSwatchButton(
                preset: preset,
                displayColor: preset == GamepadCursorColorPreset.theme
                    ? cs.primary
                    : preset.fixedColor!,
                selected: preset == selected,
                onTap: () => onSelected(preset),
              ),
          ],
        ),
      ),
    );
  }
}

class _ColorPresetSwatchButton extends StatelessWidget {
  const _ColorPresetSwatchButton({
    required this.preset,
    required this.displayColor,
    required this.selected,
    required this.onTap,
  });

  final GamepadCursorColorPreset preset;
  final Color displayColor;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String label = gamepadCursorColorLabel(preset);
    return FushiTooltip(
      message: label,
      child: Semantics(
        button: true,
        selected: selected,
        label: label,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: ValueKey<String>('gamepad-cursor-color-${preset.wireValue}'),
            onTap: onTap,
            customBorder: const CircleBorder(),
            child: Container(
              width: 34,
              height: 34,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? cs.primary : Colors.transparent,
                  width: 2.2,
                ),
              ),
              child: FushiColorSwatch(
                color: displayColor,
                size: 26,
                shape: FushiColorSwatchShape.dot,
                borderColor: cs.outlineVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
