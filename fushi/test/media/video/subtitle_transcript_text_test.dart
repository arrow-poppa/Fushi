import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/subtitle_transcript_text.dart';

void main() {
  test('shared suffix preserves grapheme positions and Latin word starts', () {
    const String text = '😀 日本語と日本語 hello world';
    expect(subtitleGraphemeStartOffsets(text).take(3), <int>[0, 2, 3]);
    expect(subtitleTranscriptLookupSpan(text, 2), (
      start: 2,
      term: '日本語と日本語 hello world',
    ));
    expect(subtitleTranscriptLookupSpan(text, 6), (
      start: 6,
      term: '日本語 hello world',
    ));
    expect(subtitleTranscriptLookupSpan(text, 12), (
      start: 10,
      term: 'hello world',
    ));
  });

  testWidgets('caret handles key down and up before ancestor game controls', (
    WidgetTester tester,
  ) async {
    final List<LogicalKeyboardKey> escaped = <LogicalKeyboardKey>[];
    final List<int> lookups = <int>[];
    const Key paragraph = ValueKey<String>('paragraph');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Focus(
            onKeyEvent: (_, KeyEvent event) {
              escaped.add(event.logicalKey);
              return KeyEventResult.ignored;
            },
            child: SubtitleTranscriptText(
              text: '😀日本語',
              textKey: paragraph,
              style: subtitleTranscriptTextStyle(fontSize: 14, selected: true),
              keyboardLookup: true,
              onLookup: (int index, Rect _) => lookups.add(index),
            ),
          ),
        ),
      ),
    );
    Focus.of(tester.element(find.byKey(paragraph))).requestFocus();
    await tester.pump();
    for (final LogicalKeyboardKey key in <LogicalKeyboardKey>[
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.end,
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.home,
      LogicalKeyboardKey.numpadEnter,
      LogicalKeyboardKey.space,
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pump();
    }
    expect(lookups, <int>[3, 0, 0]);
    expect(escaped, isEmpty);
    expect(
      tester.widget<RichText>(find.byKey(paragraph)).text.toPlainText(),
      '😀日本語',
    );
  });

  test('lookup highlight grapheme range maps to UTF-16 and clamps', () {
    // '😀' is two UTF-16 units: grapheme 1 starts at offset 2.
    expect(
      subtitleTranscriptHighlightUtf16Range('😀日本語', (start: 1, count: 2)),
      (start: 2, count: 2),
    );
    expect(
      subtitleTranscriptHighlightUtf16Range('😀日本語', (start: 0, count: 9)),
      (start: 0, count: 5),
    );
    expect(subtitleTranscriptHighlightUtf16Range('日本語', null), isNull);
    expect(
      subtitleTranscriptHighlightUtf16Range('日本語', (start: 3, count: 1)),
      isNull,
    );
    expect(
      subtitleTranscriptHighlightUtf16Range('日本語', (start: 0, count: 0)),
      isNull,
    );
  });

  testWidgets('leading text shares the line without shifting positions', (
    WidgetTester tester,
  ) async {
    const Key paragraph = ValueKey<String>('paragraph');
    const Key highlight = ValueKey<String>(
      'subtitle-transcript-lookup-highlight',
    );
    // Both hold surrogate pairs, so code units and graphemes differ.
    const String name = '𝓜ika 🎮: ';
    const String body = '🇫🇷 give up';
    final List<int> lookups = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SubtitleTranscriptText(
            text: body,
            leading: const TextSpan(text: name),
            textKey: paragraph,
            style: subtitleTranscriptTextStyle(fontSize: 20, selected: false),
            lookupHighlight: (start: 2, count: 4),
            onLookup: (int index, Rect _) => lookups.add(index),
          ),
        ),
      ),
    );
    final RenderParagraph render = tester.renderObject<RenderParagraph>(
      find.byKey(paragraph),
    );
    expect(render.text.toPlainText(), '$name$body');

    Rect box(int start, int end) => render
        .getBoxesForSelection(
          TextSelection(baseOffset: start, extentOffset: end),
        )
        .map((TextBox b) => b.toRect())
        .reduce((Rect a, Rect b) => a.expandToInclude(b));
    Offset center(int utf16) =>
        render.localToGlobal(box(utf16, utf16 + 1).center);

    // The "u" of "give up": grapheme 7 of the body.
    final Offset point = center(name.length + body.indexOf('u'));
    await tester.tapAt(point);
    await tester.pump();
    expect(lookups, <int>[7]);
    expect(
      subtitleListCharHitFromParagraph(
        render,
        body,
        textStart: name.length,
        localPosition: render.globalToLocal(point),
        globalPosition: point,
      )?.graphemeIndex,
      7,
    );

    // The name is not looked up.
    await tester.tapAt(center(name.indexOf('k')));
    await tester.pump();
    expect(lookups, <int>[7]);

    // The band is under "give", not shifted into the name.
    RRect? band;
    expect(
      find.byKey(highlight),
      paints..something((Symbol method, List<dynamic> arguments) {
        if (method != #drawRRect) return false;
        band = arguments.first as RRect;
        return true;
      }),
    );
    final Rect word = box(
      name.length + body.indexOf('give'),
      name.length + body.indexOf('give') + 4,
    );
    expect(band!.left, moreOrLessEquals(word.left, epsilon: 0.5));
    expect(band!.right, moreOrLessEquals(word.right, epsilon: 0.5));
  });

  testWidgets('lookup highlight paints under the text without moving it', (
    WidgetTester tester,
  ) async {
    const Key paragraph = ValueKey<String>('paragraph');
    const Key highlight = ValueKey<String>(
      'subtitle-transcript-lookup-highlight',
    );
    final List<(int, Rect)> lookups = <(int, Rect)>[];
    Widget app(SubtitleTranscriptHighlightRange? range) => MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 120,
          child: SubtitleTranscriptText(
            text: '今日はいい天気ですね。明日も晴れるかな',
            textKey: paragraph,
            style: subtitleTranscriptTextStyle(fontSize: 20, selected: false),
            lookupHighlight: range,
            onLookup: (int index, Rect anchor) => lookups.add((index, anchor)),
          ),
        ),
      ),
    );
    await tester.pumpWidget(app(null));
    // No highlight: the widget tree is exactly as before (no painter layer).
    expect(find.byKey(highlight), findsNothing);
    final Rect before = tester.getRect(find.byKey(paragraph));

    await tester.pumpWidget(app((start: 5, count: 2)));
    expect(find.byKey(highlight), findsOneWidget);
    expect(tester.getRect(find.byKey(paragraph)), before);
    final CustomPaint paint = tester.widget<CustomPaint>(find.byKey(highlight));
    expect(paint.painter, isNotNull);
    expect(paint.foregroundPainter, isNull);

    // Hit testing still resolves the tapped glyph through the highlight layer.
    final RenderParagraph render = tester.renderObject<RenderParagraph>(
      find.byKey(paragraph),
    );
    final Offset local = render
        .getBoxesForSelection(
          const TextSelection(baseOffset: 5, extentOffset: 6),
        )
        .first
        .toRect()
        .center;
    await tester.tapAt(render.localToGlobal(local));
    await tester.pump();
    expect(lookups.single.$1, 5);
    expect(lookups.single.$2.contains(render.localToGlobal(local)), isTrue);
  });

  testWidgets('an owner-driven caret shows without focus and clamps', (
    WidgetTester tester,
  ) async {
    const Key paragraph = ValueKey<String>('paragraph');
    Future<void> pumpCaret(int? caret) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SubtitleTranscriptText(
            text: '😀日本語',
            textKey: paragraph,
            style: subtitleTranscriptTextStyle(fontSize: 14, selected: true),
            keyboardLookup: true,
            caret: caret,
            onLookup: (int index, Rect _) {},
          ),
        ),
      ),
    );
    List<String> spans() {
      final InlineSpan text = tester
          .widget<RichText>(find.byKey(paragraph))
          .text;
      final List<String> parts = <String>[];
      text.visitChildren((InlineSpan span) {
        if (span is TextSpan && span.text != null) parts.add(span.text!);
        return true;
      });
      return parts;
    }

    await pumpCaret(null);
    expect(spans(), <String>['😀日本語'], reason: 'No caret without focus');

    await pumpCaret(2);
    expect(spans(), <String>['😀日', '本', '語']);

    await pumpCaret(99);
    expect(spans(), <String>['😀日本', '語', '']);
  });

  testWidgets('a controlled caret leaves movement to its owner and looks up '
      'at the owner caret', (WidgetTester tester) async {
    const Key paragraph = ValueKey<String>('paragraph');
    final FocusNode lineFocus = FocusNode();
    addTearDown(lineFocus.dispose);
    final List<LogicalKeyboardKey> bubbled = <LogicalKeyboardKey>[];
    final List<int> lookups = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Focus(
            onKeyEvent: (FocusNode node, KeyEvent event) {
              if (event is KeyDownEvent) bubbled.add(event.logicalKey);
              return KeyEventResult.handled;
            },
            child: Focus(
              focusNode: lineFocus,
              child: SubtitleTranscriptText(
                text: '日本語',
                textKey: paragraph,
                style: subtitleTranscriptTextStyle(
                  fontSize: 14,
                  selected: true,
                ),
                keyboardLookup: true,
                caret: 1,
                onLookup: (int index, Rect _) => lookups.add(index),
              ),
            ),
          ),
        ),
      ),
    );
    // Focus the line's own Focus (the one keyboardLookup adds).
    final Element inner = tester.element(find.byKey(paragraph));
    Focus.of(inner).requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(bubbled, <LogicalKeyboardKey>[
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.end,
    ]);
    expect(lookups, <int>[1], reason: 'Enter looks up at the owner caret');
    final List<String> parts = <String>[];
    tester.widget<RichText>(find.byKey(paragraph)).text.visitChildren((
      InlineSpan span,
    ) {
      if (span is TextSpan && span.text != null) parts.add(span.text!);
      return true;
    });
    expect(parts, <String>['日', '本', '語'], reason: 'Caret stays at 1');
  });

  group('pictures in the line', () {
    const Key paragraph = ValueKey<String>('paragraph');
    const Key highlight = ValueKey<String>(
      'subtitle-transcript-lookup-highlight',
    );
    const String name = '𝓜ika: ';
    // The second picture stands for two words, and one word is a surrogate pair.
    const String text = '見て KEKW 日本語 Clap Rain 食べた 👍 Kappa end';
    const String drawn = '見て \uFFFC 日本語 \uFFFC 食べた 👍 \uFFFC end';
    const List<String> words = <String>['見て', '日本語', '食べた', '👍', 'end'];

    SubtitleTranscriptPicture picture(String source, Size size) =>
        SubtitleTranscriptPicture(
          source: source,
          size: size,
          child: const ColoredBox(color: Colors.teal),
        );
    InlineSpan rich() => TextSpan(
      children: <InlineSpan>[
        const TextSpan(text: '見て '),
        picture('KEKW', const Size(32, 32)),
        const TextSpan(
          text: ' 日本語 ',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        picture('Clap Rain', const Size(90, 32)),
        const TextSpan(text: ' 食べた 👍 '),
        picture('Kappa', const Size(16, 32)),
        const TextSpan(text: ' end'),
      ],
    );

    int graphemeOf(String word) =>
        text.substring(0, text.indexOf(word)).characters.length;

    Future<RenderParagraph> pump(
      WidgetTester tester, {
      required List<int> lookups,
      double scale = 1,
      double width = 700,
      SubtitleTranscriptHighlightRange? range,
      int? caret,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          builder: (BuildContext context, Widget? child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: SubtitleTranscriptText(
                  text: text,
                  leading: const TextSpan(
                    text: name,
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                  richSpan: rich(),
                  textKey: paragraph,
                  style: subtitleTranscriptTextStyle(
                    fontSize: 20,
                    selected: false,
                  ),
                  lookupHighlight: range,
                  caret: caret,
                  onLookup: (int index, Rect _) => lookups.add(index),
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      return tester.renderObject<RenderParagraph>(find.byKey(paragraph));
    }

    List<Rect> boxes(RenderParagraph render, int start, int end) => render
        .getBoxesForSelection(
          TextSelection(baseOffset: start, extentOffset: end),
        )
        .map((TextBox box) => box.toRect())
        .toList();

    test('are one position in the paragraph and their text outside it', () {
      final SubtitleTranscriptSpanMap map = SubtitleTranscriptSpanMap.of(
        TextSpan(children: <InlineSpan>[rich()]),
      );
      expect(map.textLength, text.length);
      for (final String word in words) {
        expect(
          map.spanRangeForTextRange(
            text.indexOf(word),
            text.indexOf(word) + word.length,
          ),
          (start: drawn.indexOf(word), end: drawn.indexOf(word) + word.length),
          reason: word,
        );
      }
      final int kekw = text.indexOf('KEKW');
      expect(map.spanOffsetForTextOffset(kekw), kekw);
      expect(map.spanOffsetForTextOffset(kekw + 1), isNull);
      expect(map.spanOffsetForTextOffset(kekw + 4), kekw + 1);
      expect(map.spanOffsetForTextOffset(text.length), drawn.length);
      // Part of a picture is the whole of it.
      expect(map.spanRangeForTextRange(kekw + 1, kekw + 2), (
        start: kekw,
        end: kekw + 1,
      ));

      final SubtitleTranscriptSpanMap plain = SubtitleTranscriptSpanMap.of(
        const TextSpan(text: text),
      );
      expect(plain.spanRangeForTextRange(3, 9), (start: 3, end: 9));
      expect(
        plain.placeholderDimensions(
          textScaler: TextScaler.noScaling,
          maxWidth: 100,
        ),
        isNull,
      );
    });

    // Narrow enough to wrap, and narrower than the wide picture when scaled.
    for (final (double scale, double width) in <(double, double)>[
      (1, 700),
      (1, 150),
      (1.5, 700),
      (1.5, 120),
    ]) {
      final String size = 'at scale $scale and width $width';

      testWidgets('the line laid out again matches the real one $size', (
        WidgetTester tester,
      ) async {
        final RenderParagraph render = await pump(
          tester,
          lookups: <int>[],
          scale: scale,
          width: width,
        );
        expect(render.text.toPlainText(), '$name$drawn');
        final TextPainter painter =
            TextPainter(
                text: render.text,
                textDirection: TextDirection.ltr,
                textScaler: render.textScaler,
              )
              ..setPlaceholderDimensions(
                SubtitleTranscriptSpanMap.of(render.text).placeholderDimensions(
                  textScaler: render.textScaler,
                  maxWidth: width,
                ),
              )
              ..layout(maxWidth: width);
        addTearDown(painter.dispose);
        expect(painter.height, render.size.height);
        final TextSelection all = TextSelection(
          baseOffset: 0,
          extentOffset: '$name$drawn'.length,
        );
        expect(
          painter.getBoxesForSelection(all),
          render.getBoxesForSelection(all),
        );
      });

      testWidgets('every character around them is looked up exactly $size', (
        WidgetTester tester,
      ) async {
        final List<int> lookups = <int>[];
        final RenderParagraph render = await pump(
          tester,
          lookups: lookups,
          scale: scale,
          width: width,
        );
        SubtitleListCharHit? barrier(Offset point) =>
            subtitleListCharHitFromParagraph(
              render,
              text,
              textStart: name.length,
              localPosition: point,
              globalPosition: render.localToGlobal(point),
              exactOnly: true,
            );
        for (final String word in words) {
          int at = name.length + drawn.indexOf(word);
          int expected = graphemeOf(word);
          for (final String grapheme in word.characters) {
            final Offset point = boxes(
              render,
              at,
              at + grapheme.length,
            ).first.center;
            lookups.clear();
            await tester.tapAt(render.localToGlobal(point));
            expect(lookups, <int>[expected], reason: '$grapheme of $word');
            expect(barrier(point)?.graphemeIndex, expected, reason: grapheme);
            at += grapheme.length;
            expected++;
          }
        }

        lookups.clear();
        int at = drawn.indexOf('\uFFFC');
        while (at >= 0) {
          final Rect box = boxes(
            render,
            name.length + at,
            name.length + at + 1,
          ).single;
          // The rim too, where the character beside it is within reach.
          for (final Offset point in <Offset>[
            box.center,
            box.centerLeft + const Offset(0.5, 0),
            box.centerRight - const Offset(0.5, 0),
          ]) {
            await tester.tapAt(render.localToGlobal(point));
            expect(lookups, isEmpty, reason: 'picture at $at, $point');
            expect(barrier(point), isNull);
          }
          at = drawn.indexOf('\uFFFC', at + 1);
        }
      });

      testWidgets('the band is under the word that is looked up $size', (
        WidgetTester tester,
      ) async {
        for (final String word in words) {
          final RenderParagraph render = await pump(
            tester,
            lookups: <int>[],
            scale: scale,
            width: width,
            range: (start: graphemeOf(word), count: word.characters.length),
          );
          final List<RRect> bands = <RRect>[];
          expect(
            find.byKey(highlight),
            paints..everything((Symbol method, List<dynamic> arguments) {
              if (method == #drawRRect) bands.add(arguments.first as RRect);
              return true;
            }),
          );
          expect(tester.takeException(), isNull);
          final int at = name.length + drawn.indexOf(word);
          final List<Rect> live = boxes(render, at, at + word.length);
          expect(bands, isNotEmpty, reason: word);
          expect(
            <double>[bands.first.left, bands.first.top],
            <Matcher>[
              moreOrLessEquals(live.first.left, epsilon: 0.5),
              moreOrLessEquals(live.first.top, epsilon: 0.5),
            ],
            reason: word,
          );
          expect(
            <double>[bands.last.right, bands.last.bottom],
            <Matcher>[
              moreOrLessEquals(live.last.right, epsilon: 0.5),
              moreOrLessEquals(live.last.bottom, epsilon: 0.5),
            ],
            reason: word,
          );
        }
      });
    }

    testWidgets('a cursor shows the plain text', (WidgetTester tester) async {
      final List<int> lookups = <int>[];
      final RenderParagraph render = await pump(
        tester,
        lookups: lookups,
        caret: 3,
        range: (start: graphemeOf('end'), count: 3),
      );
      expect(render.text.toPlainText(), '$name$text');
      final int at = name.length + text.indexOf('KEKW');
      await tester.tapAt(
        render.localToGlobal(boxes(render, at, at + 1).first.center),
      );
      expect(lookups, <int>[graphemeOf('KEKW')]);
    });
  });
}
