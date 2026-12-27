import 'package:material_ui/material_ui.dart';
import 'package:fushi/src/media/video/video_apple_chrome.dart';
import 'package:fushi/src/media/video/video_chrome_colors.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';

/// One button of [VideoPortraitLiveOverlay].
typedef VideoPortraitLiveAction = ({
  Key key,
  IconData icon,
  String tooltip,
  VoidCallback onPressed,
});

/// The corners of the video strip in the live-only portrait layout: back at the
/// top start, playback actions at the top end, the live status at the bottom
/// start, and at the bottom end rotation with what goes beside it. Play / pause
/// stays in the centre, drawn by the player's compact chrome, so nothing here
/// covers it.
///
/// The page shows and hides the whole overlay with the player's controls. Only
/// the buttons take taps: a tap anywhere else reaches the player underneath.
class VideoPortraitLiveOverlay extends StatelessWidget {
  const VideoPortraitLiveOverlay({
    required this.back,
    required this.actions,
    required this.fullscreen,
    required this.status,
    required this.apple,
    this.bottomActions = const <VideoPortraitLiveAction>[],
    super.key,
  });

  final VideoPortraitLiveAction back;

  /// Top end, in order.
  final List<VideoPortraitLiveAction> actions;
  final VideoPortraitLiveAction fullscreen;

  /// Bottom end before [fullscreen], in order.
  final List<VideoPortraitLiveAction> bottomActions;

  /// The live badge and the viewer count. Not a button.
  final Widget status;

  /// Whether the player draws Apple glass controls.
  final bool apple;

  /// Tap target of every button.
  static const double targetSize = 48;

  /// What a card on the picture keeps free to touch none of the corners: the
  /// back button at the start, the button rows at the end, and the live status
  /// below. [topActions] and [bottomActions] are how many buttons go into
  /// [actions] and [VideoPortraitLiveOverlay.bottomActions].
  ///
  /// The card ends beside the top row, which is beside the bottom row too while
  /// that one is no wider. A wider bottom row stays below the card instead: on
  /// a phone every button is a seventh of the picture's width.
  static EdgeInsetsDirectional cardMarginFor({
    required int topActions,
    required int bottomActions,
  }) => EdgeInsetsDirectional.fromSTEB(
    targetSize + 8,
    8,
    targetSize * topActions + 8,
    bottomActions < topActions ? targetSize - 4 : targetSize + 8,
  );

  static const double _scrimHeight = 64;

  Widget _button(VideoPortraitLiveAction action) {
    if (apple) {
      return VideoGlassCircleButton(
        key: action.key,
        icon: action.icon,
        tooltip: action.tooltip,
        onPressed: action.onPressed,
        size: targetSize,
      );
    }
    return FushiIconButtonControl(
      key: action.key,
      icon: FushiIcon(action.icon),
      tooltip: action.tooltip,
      onPressed: action.onPressed,
      color: videoChromeNeutralForeground,
      constraints: const BoxConstraints(
        minWidth: targetSize,
        minHeight: targetSize,
      ),
    );
  }

  /// Keeps white glyphs readable over a bright picture.
  Widget _scrim(AlignmentGeometry from, AlignmentGeometry to) => IgnorePointer(
    child: DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: from,
          end: to,
          colors: <Color>[
            apple ? const Color(0x33000000) : const Color(0x73000000),
            const Color(0x00000000),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    // The strip already starts under the status bar, so only the side insets
    // are left to keep clear of a cutout.
    final EdgeInsets padding = MediaQuery.paddingOf(context);
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: _scrimHeight,
          child: _scrim(Alignment.topCenter, Alignment.bottomCenter),
        ),
        Positioned(
          bottom: 0,
          left: 0,
          right: 0,
          height: _scrimHeight,
          child: _scrim(Alignment.bottomCenter, Alignment.topCenter),
        ),
        Padding(
          padding: EdgeInsets.only(left: padding.left, right: padding.right),
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              PositionedDirectional(top: 4, start: 4, child: _button(back)),
              PositionedDirectional(
                top: 4,
                end: 4,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    for (final VideoPortraitLiveAction action in actions)
                      _button(action),
                  ],
                ),
              ),
              PositionedDirectional(
                start: 12,
                end: targetSize * (bottomActions.length + 1) + 8,
                bottom: 4,
                height: targetSize,
                // Text takes hits of its own, which would keep a tap here from
                // the player.
                child: IgnorePointer(
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: status,
                  ),
                ),
              ),
              PositionedDirectional(
                bottom: 4,
                end: 4,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    for (final VideoPortraitLiveAction action in bottomActions)
                      _button(action),
                    _button(fullscreen),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
