import 'package:flutter/painting.dart';

/// A sender's colour as it reads on the chat panel. Twitch lets a viewer pick any
/// colour, so one too close to the background is lightened, or darkened on a
/// light background, keeping its hue, until it reads at [minContrast].
abstract final class LiveChatNameColor {
  /// WCAG AA for body text.
  static const double minContrast = 4.5;

  static const Color _white = Color(0xFFFFFFFF);
  static const Color _black = Color(0xFF000000);

  /// The colours met are few; a runaway set is dropped rather than kept.
  static const int _cacheLimit = 512;
  static final Map<(int, int), Color> _cache = <(int, int), Color>{};

  /// [argb] adjusted for [surface]. A translucent surface lies over the video
  /// page, which is black.
  static Color on(Color surface, int argb) {
    final Color base = surface.a < 1
        ? Color.alphaBlend(surface, _black)
        : surface;
    final (int, int) key = (argb, base.toARGB32());
    final Color? known = _cache[key];
    if (known != null) return known;
    if (_cache.length >= _cacheLimit) _cache.clear();
    return _cache[key] = _readable(Color(argb), base);
  }

  static Color _readable(Color color, Color surface) {
    if (_contrast(color, surface) >= minContrast) return color;
    // White on a dark surface, black on a light one: the one that contrasts
    // more always reaches the minimum.
    final bool lighten =
        _contrast(_white, surface) >= _contrast(_black, surface);
    final HSLColor hsl = HSLColor.fromColor(color);
    // The lightness nearest the sender's that reads.
    double failing = hsl.lightness;
    double reading = lighten ? 1 : 0;
    Color best = lighten ? _white : _black;
    for (int step = 0; step < 10; step++) {
      final double middle = (failing + reading) / 2;
      final Color candidate = Color(
        hsl.withLightness(middle).toColor().toARGB32(),
      );
      if (_contrast(candidate, surface) >= minContrast) {
        reading = middle;
        best = candidate;
      } else {
        failing = middle;
      }
    }
    return best;
  }

  static double _contrast(Color a, Color b) {
    final double la = a.computeLuminance() + 0.05;
    final double lb = b.computeLuminance() + 0.05;
    return la > lb ? la / lb : lb / la;
  }
}
