import 'package:flutter/widgets.dart';

/// The grip on the line between the player and the live chat, which decides how
/// much of the screen each of them gets: under the video in portrait
/// ([Axis.vertical]), on the left edge of the chat in landscape
/// ([Axis.horizontal]).
///
/// It follows the finger from the [extent] the drag started at, and reports
/// where that would put the line. What is allowed is up to the owner, so a
/// finger that went past a limit has to come back to it before the line moves.
///
/// A gesture and a pill, the same under both design systems.
class VideoSplitHandle extends StatefulWidget {
  const VideoSplitHandle({
    required this.axis,
    required this.extent,
    required this.onChanged,
    required this.onEnd,
    required this.onCancel,
    required this.onReset,
    required this.label,
    required this.color,
    this.hitWidth = 24,
    this.onHover,
    super.key,
  });

  /// The way it is dragged.
  final Axis axis;

  /// The height of the video, or the width of the chat, as it is on screen.
  final double extent;

  /// Where the drag puts [extent], limits aside.
  final ValueChanged<double> onChanged;
  final VoidCallback onEnd;
  final VoidCallback onCancel;

  /// A double tap: back to the size the layout picks itself.
  final VoidCallback onReset;

  /// What it does, for a screen reader.
  final String label;
  final Color color;

  /// How far the grip reaches into the chat in landscape.
  final double hitWidth;

  /// Whether a mouse is on it, for a page that sets the cursor on its own.
  final ValueChanged<bool>? onHover;

  /// How tall the grip is in portrait. More than the gap it is drawn in
  /// ([pillInset] centres it there): the rest reaches into the chat.
  static const double hitHeight = 24;

  /// The pill's distance to the video's edge.
  static const double pillInset = 6;

  @override
  State<VideoSplitHandle> createState() => _VideoSplitHandleState();
}

class _VideoSplitHandleState extends State<VideoSplitHandle> {
  /// Where the finger is; null while there is no drag. Kept here because
  /// several moves can come between two frames, with [VideoSplitHandle.extent]
  /// still the old one.
  double? _dragged;
  bool _hovered = false;

  void _start(DragStartDetails _) => _dragged = widget.extent;

  void _moveBy(double delta) {
    final double next = (_dragged ?? widget.extent) + delta;
    _dragged = next;
    widget.onChanged(next);
  }

  void _end(DragEndDetails _) {
    _dragged = null;
    widget.onEnd();
  }

  void _cancel() {
    _dragged = null;
    widget.onCancel();
  }

  void _hover(bool hovered) {
    _hovered = hovered;
    widget.onHover?.call(hovered);
  }

  @override
  void dispose() {
    // A region that is taken away under the mouse is not told about an exit.
    if (_hovered) widget.onHover?.call(false);
    super.dispose();
  }

  Widget _pill(Size size) => SizedBox.fromSize(
    size: size,
    child: DecoratedBox(
      decoration: ShapeDecoration(
        shape: const StadiumBorder(),
        color: widget.color,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final bool vertical = widget.axis == Axis.vertical;
    return Semantics(
      container: true,
      label: widget.label,
      child: MouseRegion(
        cursor: vertical
            ? SystemMouseCursors.resizeUpDown
            : SystemMouseCursors.resizeLeftRight,
        // The chat has no gap to spare for the grip in landscape: what is not a
        // drag along [axis] or a double tap still reaches the message under it.
        // An opaque region would keep every pointer.
        opaque: vertical,
        onEnter: (_) => _hover(true),
        onExit: (_) => _hover(false),
        child: vertical
            ? GestureDetector(
                behavior: HitTestBehavior.opaque,
                onVerticalDragStart: _start,
                onVerticalDragUpdate: (DragUpdateDetails details) =>
                    _moveBy(details.delta.dy),
                onVerticalDragEnd: _end,
                onVerticalDragCancel: _cancel,
                onDoubleTap: widget.onReset,
                child: SizedBox(
                  height: VideoSplitHandle.hitHeight,
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: Padding(
                      padding: const EdgeInsets.only(
                        top: VideoSplitHandle.pillInset,
                      ),
                      child: _pill(const Size(40, 4)),
                    ),
                  ),
                ),
              )
            : GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragStart: _start,
                onHorizontalDragUpdate: (DragUpdateDetails details) =>
                    _moveBy(-details.delta.dx),
                onHorizontalDragEnd: _end,
                onHorizontalDragCancel: _cancel,
                onDoubleTap: widget.onReset,
                child: SizedBox(
                  width: widget.hitWidth,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 2),
                      child: _pill(const Size(4, 40)),
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}
