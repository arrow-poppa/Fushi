/// Shared Twitch visual styling (dark and light surfaces, purple accents, red
/// LIVE badges, and thumbnail overlays) layered onto Fushi's design system.
///
/// Uses `material_ui`, `FushiIcons`, and theme text styles exclusively: no bare
/// Material controls, no literal `fontSize`, no platform checks, and no
/// trademarked artwork.
library;

import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:intl/intl.dart' show NumberFormat;
import 'package:material_ui/material_ui.dart';

/// Core Twitch-like color tokens for dark and light appearances.
final class TwitchPalette {
  const TwitchPalette({
    required this.brightness,
    required this.background,
    required this.surface,
    required this.surfaceElevated,
    required this.surfaceButton,
    required this.border,
    required this.textPrimary,
    required this.textSecondary,
    required this.accent,
    required this.accentText,
    required this.accentSubtle,
    required this.liveRed,
  });

  /// Signature purple accent (primary actions and selected toggles).
  static const Color purple = Color(0xFF9146FF);

  /// Lighter purple for dark-surface text, icons, and tab underlines.
  static const Color purpleLight = Color(0xFFA970FF);

  /// Deeper purple for light-surface contrast.
  static const Color purpleDark = Color(0xFF772CE8);

  /// Live status red (matches `TwitchStreamCard.liveRed`).
  static const Color liveRedColor = Color(0xFFED101A);

  static const TwitchPalette dark = TwitchPalette(
    brightness: Brightness.dark,
    background: Color(0xFF0E0E10),
    surface: Color(0xFF18181B),
    surfaceElevated: Color(0xFF1F1F23),
    surfaceButton: Color(0xFF26262C),
    border: Color(0xFF2F2F35),
    textPrimary: Color(0xFFEFEFF1),
    textSecondary: Color(0xFFADADB8),
    accent: purple,
    accentText: purpleLight,
    accentSubtle: Color(0x2E9146FF),
    liveRed: liveRedColor,
  );

  static const TwitchPalette light = TwitchPalette(
    brightness: Brightness.light,
    background: Color(0xFFF7F7F8),
    surface: Color(0xFFFFFFFF),
    surfaceElevated: Color(0xFFEFEFF1),
    surfaceButton: Color(0xFFE5E5E9),
    border: Color(0xFFDADAE0),
    textPrimary: Color(0xFF0E0E10),
    textSecondary: Color(0xFF53535F),
    accent: purple,
    accentText: purpleDark,
    accentSubtle: Color(0x1F9146FF),
    liveRed: liveRedColor,
  );

  static TwitchPalette of(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark ? dark : light;

  final Brightness brightness;
  final Color background;
  final Color surface;
  final Color surfaceElevated;
  final Color surfaceButton;
  final Color border;
  final Color textPrimary;
  final Color textSecondary;
  final Color accent;
  final Color accentText;
  final Color accentSubtle;
  final Color liveRed;
}

/// Derives a Twitch-styled [ThemeData] from the ambient Fushi theme so every
/// Fushi control (`FushiCard`, `FushiFilledButton`, `AdaptiveSettings*`, chips,
/// switches) renders with Twitch's surfaces and purple accent.
ThemeData twitchThemeOf(BuildContext context) {
  final ThemeData base = Theme.of(context);
  final TwitchPalette p = TwitchPalette.of(context);
  final bool dark = p.brightness == Brightness.dark;
  final ColorScheme scheme = base.colorScheme.copyWith(
    brightness: p.brightness,
    primary: p.accent,
    onPrimary: Colors.white,
    primaryContainer: dark ? const Color(0xFF3A1C6E) : const Color(0xFFEDE2FF),
    onPrimaryContainer: dark
        ? const Color(0xFFEFEFF1)
        : const Color(0xFF2A0C5E),
    secondary: p.accentText,
    onSecondary: dark ? const Color(0xFF0E0E10) : Colors.white,
    secondaryContainer: dark
        ? const Color(0xFF2B223C)
        : const Color(0xFFEAE2F8),
    onSecondaryContainer: p.textPrimary,
    surface: p.background,
    onSurface: p.textPrimary,
    onSurfaceVariant: p.textSecondary,
    surfaceContainerLowest: p.background,
    surfaceContainerLow: p.surface,
    surfaceContainer: p.surface,
    surfaceContainerHigh: p.surfaceElevated,
    surfaceContainerHighest: p.surfaceButton,
    outline: p.border,
    outlineVariant: p.border,
  );
  return base.copyWith(
    colorScheme: scheme,
    scaffoldBackgroundColor: p.background,
    dividerColor: p.border,
  );
}

/// Applies [twitchThemeOf] to a Twitch screen or embedded settings subtree.
class TwitchThemeScope extends StatelessWidget {
  const TwitchThemeScope({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      Theme(data: twitchThemeOf(context), child: child);
}

/// Compact red LIVE pill matching Twitch's mobile client.
class TwitchLiveBadge extends StatelessWidget {
  const TwitchLiveBadge({super.key, this.label = 'LIVE'});

  final String label;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: TwitchPalette.liveRedColor,
        borderRadius: BorderRadius.all(Radius.circular(4)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            color: Colors.white,
            fontWeight: FontWeight.w800,
            letterSpacing: 0.4,
            height: 1.15,
          ),
        ),
      ),
    );
  }
}

/// Dark translucent pill placed over thumbnails (viewer counts, VOD durations).
class TwitchOverlayBadge extends StatelessWidget {
  const TwitchOverlayBadge(this.label, {super.key, this.leading});

  final String label;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: Color(0xCC0E0E10),
        borderRadius: BorderRadius.all(Radius.circular(4)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (leading != null) ...<Widget>[
              leading!,
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: theme.textTheme.labelSmall?.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.w700,
                height: 1.15,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Purple verified partner checkmark badge.
class TwitchVerifiedBadge extends StatelessWidget {
  const TwitchVerifiedBadge({super.key, this.size = 16});

  final double size;

  @override
  Widget build(BuildContext context) => FushiIcon(
    FushiIcons.verified,
    size: size,
    fill: 1,
    color: TwitchPalette.purpleLight,
    semanticLabel: 'Partner',
  );
}

/// Formats follower or viewer counts like Twitch (`4.9K`, `2.5M`).
String twitchFormatCompactCount(BuildContext context, int count) =>
    NumberFormat.compact(
      locale: Localizations.localeOf(context).languageCode,
    ).format(count);

/// Formats a VOD or clip duration (`5:00`, `27:33:21`, `0:42`).
String twitchFormatDuration(Duration duration) {
  final int totalSeconds = duration.inSeconds;
  if (totalSeconds <= 0) return '0:00';
  final int hours = totalSeconds ~/ 3600;
  final int minutes = (totalSeconds % 3600) ~/ 60;
  final int seconds = totalSeconds % 60;
  final String sec = seconds.toString().padLeft(2, '0');
  if (hours > 0) {
    final String min = minutes.toString().padLeft(2, '0');
    return '$hours:$min:$sec';
  }
  return '$minutes:$sec';
}
