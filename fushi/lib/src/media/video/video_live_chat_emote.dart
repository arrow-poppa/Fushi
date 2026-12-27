import 'package:flutter/widgets.dart';
import 'package:fushi/src/media/video/subtitle_transcript_text.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_emote_store.dart';

/// How much higher than its text an emote is.
const double _kEmoteHeight = 1.6;

/// The place of [emote] in a chat line written at [textSize]. Known before the
/// picture is, so a line does not move when it arrives.
Size liveChatEmoteSize(LiveChatEmote emote, double textSize) {
  final double height = (textSize * _kEmoteHeight).roundToDouble();
  final int width = emote.width ?? 0, tall = emote.height ?? 0;
  if (width <= 0 || tall <= 0) return Size.square(height);
  return Size(height * (width / tall).clamp(0.5, 4.0), height);
}

/// What emotes between text of [textSize] are decoded at for the screen of [context].
/// Text scaling applies to the pictures in a line as well.
int liveChatEmoteDecodeHeightOf(BuildContext context, double textSize) =>
    liveChatEmoteDecodeHeight(
      MediaQuery.textScalerOf(context).scale(textSize) *
          _kEmoteHeight *
          MediaQuery.devicePixelRatioOf(context),
    );

/// [emote] in place of [source], the text it stands for.
SubtitleTranscriptPicture liveChatEmoteSpan(
  LiveChatEmote emote, {
  required String source,
  required double textSize,
  required int decodeHeight,
  required LiveChatEmoteStore store,
  required ValueChanged<String> onFailed,
}) => SubtitleTranscriptPicture(
  source: source,
  size: liveChatEmoteSize(emote, textSize),
  child: LiveChatEmotePicture(
    emote: emote,
    label: source,
    decodeHeight: decodeHeight,
    store: store,
    onFailed: onFailed,
  ),
);

/// An emote and the ones drawn over it, all in the room this is given. Empty while
/// it loads. Content, the same in every design system.
///
/// A new frame only paints it again: nothing is built or laid out for one.
class LiveChatEmotePicture extends StatefulWidget {
  const LiveChatEmotePicture({
    required this.emote,
    required this.label,
    required this.decodeHeight,
    required this.store,
    required this.onFailed,
    super.key,
  });

  final LiveChatEmote emote;

  /// What a screen reader says.
  final String label;

  /// See [liveChatEmoteDecodeHeight].
  final int decodeHeight;
  final LiveChatEmoteStore store;

  /// Told the address of [emote] when it cannot be shown, never while this is built.
  /// One drawn over it that cannot be shown is left out.
  final ValueChanged<String> onFailed;

  @override
  State<LiveChatEmotePicture> createState() => _LiveChatEmotePictureState();
}

class _LiveChatEmotePictureState extends State<LiveChatEmotePicture> {
  /// [LiveChatEmotePicture.emote] first, then what is drawn over it. A new list
  /// whenever they are others.
  List<LiveChatEmoteMount> _mounts = const <LiveChatEmoteMount>[];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool moving =
        TickerMode.valuesOf(context).enabled &&
        !MediaQuery.disableAnimationsOf(context);
    if (_mounts.isEmpty) {
      _mounts = _mountAll(moving);
    } else {
      for (final LiveChatEmoteMount mount in _mounts) {
        mount.moving = moving;
      }
    }
  }

  @override
  void didUpdateWidget(LiveChatEmotePicture oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.emote, widget.emote) &&
        identical(oldWidget.store, widget.store) &&
        oldWidget.decodeHeight == widget.decodeHeight) {
      return;
    }
    // The new ones first: a picture both show must not be given up in between.
    final List<LiveChatEmoteMount> old = _mounts;
    _mounts = _mountAll(old.first.moving);
    _disposeAll(old);
  }

  @override
  void dispose() {
    _disposeAll(_mounts);
    super.dispose();
  }

  List<LiveChatEmoteMount> _mountAll(bool moving) => <LiveChatEmoteMount>[
    _mount(widget.emote, moving, () => widget.onFailed(widget.emote.url)),
    for (final LiveChatEmote overlay in widget.emote.overlays)
      _mount(overlay, moving),
  ];

  LiveChatEmoteMount _mount(
    LiveChatEmote emote,
    bool moving, [
    VoidCallback? onFailed,
  ]) => widget.store.mount(
    emote.url,
    height: widget.decodeHeight,
    moving: moving,
    onFailed: onFailed,
  );

  static void _disposeAll(List<LiveChatEmoteMount> mounts) {
    for (final LiveChatEmoteMount mount in mounts) {
      mount.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final Widget pictures = CustomPaint(
      size: Size.infinite,
      painter: _EmotePainter(_mounts),
    );
    final bool moves =
        widget.emote.animated ||
        widget.emote.overlays.any((LiveChatEmote e) => e.animated);
    return Semantics(
      label: widget.label,
      image: true,
      excludeSemantics: true,
      // A new frame of a moving emote repaints the emote and not its line.
      child: moves ? RepaintBoundary(child: pictures) : pictures,
    );
  }
}

class _EmotePainter extends CustomPainter {
  _EmotePainter(this.mounts) : super(repaint: Listenable.merge(mounts));

  final List<LiveChatEmoteMount> mounts;

  @override
  void paint(Canvas canvas, Size size) {
    for (final LiveChatEmoteMount mount in mounts) {
      if (mount.image case final image?) {
        paintImage(
          canvas: canvas,
          rect: Offset.zero & size,
          image: image,
          fit: BoxFit.contain,
          filterQuality: FilterQuality.medium,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_EmotePainter oldDelegate) =>
      !identical(oldDelegate.mounts, mounts);
}
