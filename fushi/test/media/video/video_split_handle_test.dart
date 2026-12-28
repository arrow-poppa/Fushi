import 'dart:ui' show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/video_split_handle.dart';
import 'package:material_ui/material_ui.dart';

/// The grip between the player and the live chat, on its own. Its owner here
/// keeps the size between 100 and 300, as the page keeps it within its limits.
class _Owner extends StatefulWidget {
  const _Owner(this.axis);

  final Axis axis;

  @override
  State<_Owner> createState() => _OwnerState();
}

class _OwnerState extends State<_Owner> {
  double extent = 200;
  bool shown = true;
  final List<double> reported = <double>[];
  final List<bool> hovers = <bool>[];
  int ends = 0;
  int resets = 0;
  int tapsBelow = 0;

  void hide() => setState(() => shown = false);

  @override
  Widget build(BuildContext context) => Stack(
    children: <Widget>[
      Positioned.fill(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => tapsBelow++,
        ),
      ),
      if (shown)
        Positioned(
          left: 0,
          top: 0,
          right: widget.axis == Axis.vertical ? 0 : null,
          bottom: widget.axis == Axis.vertical ? null : 0,
          child: VideoSplitHandle(
            axis: widget.axis,
            extent: extent,
            onChanged: (double next) {
              reported.add(next);
              setState(() => extent = next.clamp(100, 300).toDouble());
            },
            onEnd: () => ends++,
            onCancel: () {},
            onReset: () => resets++,
            onHover: hovers.add,
            label: 'Resize',
            color: Colors.white,
          ),
        ),
    ],
  );
}

Future<_OwnerState> _pump(WidgetTester tester, Axis axis) async {
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: _Owner(axis))));
  return tester.state<_OwnerState>(find.byType(_Owner));
}

void main() {
  final Finder handle = find.byType(VideoSplitHandle);

  // The chat is on the right, so in landscape it grows as the finger goes left.
  for (final (Axis axis, Offset grow) in <(Axis, Offset)>[
    (Axis.vertical, const Offset(0, 1)),
    (Axis.horizontal, const Offset(-1, 0)),
  ]) {
    group('${axis.name} drag', () {
      testWidgets('follows every move, also several in one frame', (
        WidgetTester tester,
      ) async {
        final _OwnerState owner = await _pump(tester, axis);
        final TestGesture finger = await tester.startGesture(
          tester.getCenter(handle),
        );
        // What it takes to tell a drag from a tap does not count.
        await finger.moveBy(grow * 30);
        await finger.moveBy(grow * 10);
        await finger.moveBy(grow * 15);
        expect(owner.reported.last, 225);
        await tester.pump();
        await finger.moveBy(grow * -5);
        expect(owner.reported.last, 220);
        expect(owner.ends, 0);

        await finger.up();
        expect(owner.ends, 1);
        await tester.pump();

        // The next one starts where this one was left.
        final TestGesture again = await tester.startGesture(
          tester.getCenter(handle),
        );
        await again.moveBy(grow * 30);
        await again.moveBy(grow * 10);
        expect(owner.reported.last, 230);
        await again.up();
        // Past the timer with which the grip tells a double tap.
        await tester.pump(const Duration(milliseconds: 500));
        expect(owner.ends, 2);
      });

      testWidgets('comes back from a limit with the finger', (
        WidgetTester tester,
      ) async {
        final _OwnerState owner = await _pump(tester, axis);
        final TestGesture finger = await tester.startGesture(
          tester.getCenter(handle),
        );
        await finger.moveBy(grow * 30);
        await finger.moveBy(grow * 150);
        await tester.pump();
        expect(owner.extent, 300);
        // Still past the limit, then within it.
        await finger.moveBy(grow * -40);
        await tester.pump();
        expect(owner.extent, 300);
        await finger.moveBy(grow * -30);
        await tester.pump();
        expect(owner.extent, 280);
        await finger.up();
        await tester.pump(const Duration(milliseconds: 500));
      });

      testWidgets('is not what a tap or a double tap is', (
        WidgetTester tester,
      ) async {
        final _OwnerState owner = await _pump(tester, axis);
        final Offset grip = tester.getCenter(handle);
        await tester.tapAt(grip);
        await tester.pump(const Duration(milliseconds: 500));
        expect(owner.resets, 0);

        await tester.tapAt(grip);
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tapAt(grip);
        await tester.pump(const Duration(milliseconds: 500));
        expect(owner.resets, 1);
        expect(owner.reported, isEmpty);
        expect(owner.ends, 0);
      });
    });
  }

  testWidgets('in landscape a tap still reaches the message under it', (
    WidgetTester tester,
  ) async {
    final _OwnerState owner = await _pump(tester, Axis.horizontal);
    final Rect grip = tester.getRect(handle);
    expect(grip.width, 24);
    await tester.tapAt(Offset(grip.right - 6, grip.center.dy));
    await tester.pump(const Duration(milliseconds: 500));
    expect(owner.tapsBelow, 1);
  });

  testWidgets('in portrait the whole grip is its own', (
    WidgetTester tester,
  ) async {
    final _OwnerState owner = await _pump(tester, Axis.vertical);
    final Rect grip = tester.getRect(handle);
    expect(grip.height, 24);
    await tester.tapAt(Offset(grip.left + 20, grip.bottom - 3));
    await tester.pump(const Duration(milliseconds: 500));
    expect(owner.tapsBelow, 0);
  });

  testWidgets('a mouse sees the resize cursor, and is let go with the grip', (
    WidgetTester tester,
  ) async {
    MouseCursor cursor() => tester
        .widget<MouseRegion>(
          find.descendant(of: handle, matching: find.byType(MouseRegion)),
        )
        .cursor;
    await _pump(tester, Axis.vertical);
    expect(cursor(), SystemMouseCursors.resizeUpDown);
    await tester.pumpWidget(const SizedBox.shrink());
    final _OwnerState owner = await _pump(tester, Axis.horizontal);
    expect(cursor(), SystemMouseCursors.resizeLeftRight);

    final TestGesture mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
    );
    await mouse.addPointer(location: const Offset(400, 300));
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(handle));
    await tester.pump();
    expect(owner.hovers, <bool>[true]);
    // The chat closes under the mouse: the page must not go on believing it is
    // over the grip.
    owner.hide();
    await tester.pump();
    expect(owner.hovers.last, isFalse);
  });
}
