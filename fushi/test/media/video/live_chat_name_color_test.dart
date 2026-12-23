import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/live_chat_name_color.dart';

double _contrast(Color a, Color b) {
  final double la = a.computeLuminance() + 0.05;
  final double lb = b.computeLuminance() + 0.05;
  return la > lb ? la / lb : lb / la;
}

void main() {
  const Color dark = Color(0xFF18181B);
  const Color light = Color(0xFFFFFFFF);

  test('a colour that reads is kept', () {
    expect(LiveChatNameColor.on(dark, 0xFFFFFF00), const Color(0xFFFFFF00));
  });

  test('blue on a dark panel is lightened just enough, keeping its hue', () {
    final Color out = LiveChatNameColor.on(dark, 0xFF0000FF);
    expect(_contrast(out, dark), greaterThanOrEqualTo(4.5));
    expect(_contrast(out, dark), lessThan(4.7));
    expect(HSLColor.fromColor(out).hue, closeTo(240, 1));
  });

  test('near white on a light panel is darkened', () {
    final Color out = LiveChatNameColor.on(light, 0xFFFAFAF0);
    expect(_contrast(out, light), greaterThanOrEqualTo(4.5));
    expect(HSLColor.fromColor(out).lightness, lessThan(0.6));
  });

  test('a translucent panel is judged over black', () {
    const Color glass = Color(0x80FFFFFF);
    final Color out = LiveChatNameColor.on(glass, 0xFF808080);
    expect(
      _contrast(out, Color.alphaBlend(glass, const Color(0xFF000000))),
      greaterThanOrEqualTo(4.5),
    );
  });
}
