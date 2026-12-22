/// Pieces the Twitch settings sections share: the busy/error runner, the card
/// and hint layout, choice chips, a spinner and a small status pill.
///
/// Design-system widgets only. No hub, no storage and no native library are
/// touched here, and nothing imports the app model, so the settings files stay
/// leaves of the import graph.
library;

import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/components/fushi_inline_notice.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:material_ui/material_ui.dart';

/// Space between two settings groups.
const double kTwitchGroupGap = 12;

/// Runs one user action at a time for a section and keeps the value-free text
/// of what happened.
///
/// A failure is shown as the sentence of its short error code
/// ([describeTwitchError]); it never carries a URL, a token or a response.
mixin TwitchActionRunner<T extends StatefulWidget> on State<T> {
  /// An action started from this section is running.
  bool busy = false;

  /// Text of the last failure, or null.
  String? errorText;

  /// Short confirmation of the last success, or null.
  String? infoText;

  /// Runs [action] unless one is already running. [done] is the confirmation
  /// shown on success.
  Future<void> runAction(Future<void> Function() action, {String? done}) async {
    if (!mounted || busy) return;
    setState(() {
      busy = true;
      errorText = null;
      infoText = null;
    });
    try {
      await action();
      if (mounted && done != null) setState(() => infoText = done);
    } on Object catch (e) {
      if (mounted) setState(() => errorText = describeTwitchError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  /// The notice for the last failure or confirmation, or an empty box.
  Widget actionNotice() {
    final String? error = errorText;
    final String? info = infoText;
    if (error == null && info == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: kTwitchGroupGap),
      child: FushiInlineNotice(
        severity: error != null
            ? FushiNoticeSeverity.error
            : FushiNoticeSeverity.success,
        message: error ?? info ?? '',
        actions: <Widget>[
          FushiTextButton(
            onPressed: () => setState(() {
              errorText = null;
              infoText = null;
            }),
            child: const Text(TwitchText.dismiss),
          ),
        ],
      ),
    );
  }
}

/// A card that groups related rows. [padded] false is for rows that bring their
/// own padding (the settings switch and segmented rows).
class TwitchGroup extends StatelessWidget {
  const TwitchGroup({required this.children, super.key, this.padded = true});

  final List<Widget> children;
  final bool padded;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: kTwitchGroupGap),
      child: FushiCard(
        padding: padded ? const EdgeInsets.all(16) : EdgeInsets.zero,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }
}

/// A line of small explanatory text.
class TwitchHint extends StatelessWidget {
  const TwitchHint(this.text, {super.key, this.bottom = 12});

  final String text;
  final double bottom;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: bottom),
      child: Text(text, style: Theme.of(context).textTheme.bodySmall),
    );
  }
}

/// The 20-pixel progress indicator of the design system.
class TwitchSpinner extends StatelessWidget {
  const TwitchSpinner({super.key});

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: 20,
      child: adaptiveIndicator(context: context, strokeWidth: 2),
    );
  }
}

/// A row of single-choice chips over [choices] (value and label).
class TwitchChoiceChips<T extends Object> extends StatelessWidget {
  const TwitchChoiceChips({
    required this.choices,
    required this.selected,
    required this.onSelected,
    super.key,
    this.enabled = true,
  });

  final List<(T, String)> choices;
  final T? selected;
  final ValueChanged<T> onSelected;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: <Widget>[
        for (final (T, String) choice in choices)
          FushiSelectableChip(
            label: choice.$2,
            selected: choice.$1 == selected,
            onSelected: enabled ? (bool _) => onSelected(choice.$1) : null,
          ),
      ],
    );
  }
}

/// [presets] plus [current] when it is none of them, in ascending order, so a
/// stored value that is not a preset still shows (selected) instead of vanishing.
List<int> twitchPresetsWith(List<int> presets, int current) {
  final Set<int> all = <int>{...presets, current};
  return List<int>.unmodifiable(all.toList()..sort());
}

/// How a pill is tinted.
enum TwitchPillTone { neutral, good, warning, bad }

/// The tint of an endpoint health state reported by the native core.
TwitchPillTone twitchHealthTone(String state) => switch (state) {
  'healthy' => TwitchPillTone.good,
  'degraded' => TwitchPillTone.warning,
  'cooling_down' || 'open' => TwitchPillTone.bad,
  _ => TwitchPillTone.neutral,
};

/// A small rounded status label.
class TwitchPill extends StatelessWidget {
  const TwitchPill(this.label, {super.key, this.tone = TwitchPillTone.neutral});

  final String label;
  final TwitchPillTone tone;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final (Color, Color) tint = switch (tone) {
      TwitchPillTone.neutral => (
        colors.surfaceContainerHighest,
        colors.onSurfaceVariant,
      ),
      TwitchPillTone.good => (
        colors.secondaryContainer,
        colors.onSecondaryContainer,
      ),
      TwitchPillTone.warning => (
        colors.tertiaryContainer,
        colors.onTertiaryContainer,
      ),
      TwitchPillTone.bad => (colors.errorContainer, colors.onErrorContainer),
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tint.$1,
        borderRadius: const BorderRadius.all(Radius.circular(999)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(color: tint.$2),
        ),
      ),
    );
  }
}
