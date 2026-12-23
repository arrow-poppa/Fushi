import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/twitch/twitch_video_client.dart';
import 'package:fushi/src/media/video/video_controls_density.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:fushi/src/media/video/video_orientation_policy.dart';
import 'package:fushi/src/media/video/video_portrait_layout.dart';
import 'package:fushi/src/media/video/video_portrait_live_overlay.dart';
import 'package:material_ui/material_ui.dart';

const Size _phone = Size(360, 800);
const double _statusBar = 24;

/// Asked nothing while nobody is signed in: any call fails the test.
final class _SilentTransport extends Fake implements TwitchChatTransport {}

void main() {
  // The page shows the live layout when the source has a live chat. A signed-out
  // live used to have none, so an upright phone got the subtitle study layout
  // and lost the corner controls.
  testWidgets('a signed-out live keeps the live layout and offers the sign-in', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = _phone;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final ValueNotifier<int?> position = ValueNotifier<int?>(0);
    addTearDown(position.dispose);
    int signIns = 0;
    final TwitchVideoClient video = TwitchVideoClient(
      channel: 'somechannel',
      title: 'Live',
      latencyProfile: 'standard',
      resolve: () => throw UnimplementedError(),
      chat: (ValueListenable<int?> position) => TwitchLiveChatController(
        transport: _SilentTransport(),
        channel: 'somechannel',
        position: position,
        blockedBy: () => LiveChatNotice.signedOut,
        onReSignIn: () => signIns++,
      ),
    );
    addTearDown(video.close);
    final VideoLiveChatController chat = video.createLiveChat(position)!;
    addTearDown(chat.dispose);

    // What the page decides from that chat, with the subtitle list off as well:
    // that setting is about subtitles.
    final bool liveOnly = videoPortraitShowsLiveChatOnly(
      hasRealtimeChat: chat.realtime,
      hasSubtitleCues: false,
      subtitleSelected: false,
    );
    for (final bool showSubtitleList in <bool>[true, false]) {
      expect(
        resolveVideoPortraitLayout(
          mobile: true,
          screen: _phone,
          videoAspectRatio: 16 / 9,
          showSubtitleList: showSubtitleList,
          miniSurface: false,
          liveChatOnly: liveOnly,
        ),
        VideoPortraitLayoutKind.stacked,
      );
    }
    final VideoControlsDensitySpec density = resolveVideoControlsDensity(
      playerSize: Size(
        _phone.width,
        videoPortraitStripHeight(
          width: _phone.width,
          availableHeight: _phone.height - _statusBar,
          videoAspectRatio: 16 / 9,
        ),
      ),
      surface: VideoMiniSurface.none,
    );
    expect(
      videoPortraitShowsLiveOverlay(
        kind: VideoPortraitLayoutKind.stacked,
        liveChatOnly: liveOnly,
        playerDrawsBars: !density.showCenterTransport,
      ),
      isTrue,
    );

    final List<String> taps = <String>[];
    VideoPortraitLiveAction action(String name, IconData icon) => (
      key: ValueKey<String>(name),
      icon: icon,
      tooltip: name,
      onPressed: () => taps.add(name),
    );
    final ValueNotifier<VideoPortraitTab> tab = ValueNotifier<VideoPortraitTab>(
      VideoPortraitTab.chat,
    );
    addTearDown(tab.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (BuildContext context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              padding: const EdgeInsets.only(top: _statusBar, bottom: 16),
            ),
            child: Scaffold(
              body: VideoPortraitLayout(
                kind: VideoPortraitLayoutKind.stacked,
                video: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    const ColoredBox(color: Colors.black),
                    VideoPortraitLiveOverlay(
                      apple: false,
                      back: action('back', Icons.arrow_back),
                      actions: <VideoPortraitLiveAction>[
                        action('quality', Icons.high_quality),
                        action('settings', Icons.tune),
                      ],
                      fullscreen: action('fullscreen', Icons.fullscreen),
                      status: const SizedBox.shrink(),
                    ),
                  ],
                ),
                pane: (EdgeInsets insets) => VideoPortraitPane(
                  tabs: <VideoPortraitTabSpec>[
                    VideoPortraitTabSpec(
                      tab: VideoPortraitTab.chat,
                      icon: Icons.forum,
                      label: t.video_live_chat_live_title,
                      builder: (BuildContext _, EdgeInsets insets) =>
                          LayoutBuilder(
                            builder: (BuildContext _, BoxConstraints box) =>
                                VideoLiveChatPanel(
                                  chat: chat,
                                  width: box.maxWidth,
                                  colorScheme: const ColorScheme.dark(),
                                  safeAreaInsets: EdgeInsets.only(
                                    bottom: insets.bottom,
                                  ),
                                  onLookup: (_, _, _) {},
                                ),
                          ),
                    ),
                  ],
                  selected: tab,
                  onSelect: (VideoPortraitTab _) {},
                  insets: insets,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Finder signIn = find.text(t.video_live_chat_sign_in);
    expect(find.text(t.video_live_chat_signed_out), findsOneWidget);
    expect(signIn, findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('video-live-chat-retry')),
      findsNothing,
      reason: 'one way out, not two',
    );
    for (final String name in <String>[
      'back',
      'quality',
      'settings',
      'fullscreen',
    ]) {
      await tester.tap(find.byKey(ValueKey<String>(name)));
    }
    await tester.tap(signIn);
    await tester.pumpAndSettle();
    expect(taps, <String>['back', 'quality', 'settings', 'fullscreen']);
    expect(signIns, 1);
    expect(tester.takeException(), isNull);
  });
}
