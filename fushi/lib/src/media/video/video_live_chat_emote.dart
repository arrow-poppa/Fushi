import 'package:flutter/widgets.dart';
import 'package:fushi/src/media/video/subtitle_transcript_text.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/utils/net/app_http_image.dart';

/// The place of [emote] in a chat line written at [textSize]. Known before the
/// picture is, so a line does not move when it arrives.
Size liveChatEmoteSize(LiveChatEmote emote, double textSize) {
  final double height = (textSize * 1.6).roundToDouble();
  final int width = emote.width ?? 0, tall = emote.height ?? 0;
  if (width <= 0 || tall <= 0) return Size.square(height);
  return Size(
    (height * width / tall).clamp(height * 0.5, height * 3.5),
    height,
  );
}

/// [emote] in place of [source], the text it stands for.
SubtitleTranscriptPicture liveChatEmoteSpan(
  LiveChatEmote emote, {
  required String source,
  required double textSize,
  required ValueChanged<String> onFailed,
}) => SubtitleTranscriptPicture(
  source: source,
  size: liveChatEmoteSize(emote, textSize),
  child: LiveChatEmotePicture(emote: emote, label: source, onFailed: onFailed),
);

/// An emote and the ones drawn over it, all in the room this is given. Empty while
/// it loads. Content, the same in every design system.
class LiveChatEmotePicture extends StatelessWidget {
  const LiveChatEmotePicture({
    required this.emote,
    required this.label,
    required this.onFailed,
    super.key,
  });

  final LiveChatEmote emote;

  /// What a screen reader says.
  final String label;

  /// Told the address of [emote] after a frame in which it could not be shown. One
  /// drawn over it that cannot be shown is left out.
  final ValueChanged<String> onFailed;

  @override
  Widget build(BuildContext context) {
    final Widget pictures = Stack(
      alignment: Alignment.center,
      fit: StackFit.expand,
      children: <Widget>[
        _picture(emote, () {
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => onFailed(emote.url),
          );
        }),
        for (final LiveChatEmote overlay in emote.overlays) _picture(overlay),
      ],
    );
    final bool moves =
        emote.animated || emote.overlays.any((LiveChatEmote e) => e.animated);
    return Semantics(
      label: label,
      image: true,
      excludeSemantics: true,
      // A new frame of a moving emote repaints the emote and not its line.
      child: moves ? RepaintBoundary(child: pictures) : pictures,
    );
  }

  /// At its own size: a resized provider would show only the first frame. The images
  /// stay out of the disk cache, which holds few files and is the covers' as well.
  static Widget _picture(LiveChatEmote emote, [VoidCallback? onError]) => Image(
    image: AppHttpImage(emote.url),
    fit: BoxFit.contain,
    gaplessPlayback: true,
    errorBuilder: (BuildContext _, Object _, StackTrace? _) {
      onError?.call();
      return const SizedBox.shrink();
    },
  );
}
