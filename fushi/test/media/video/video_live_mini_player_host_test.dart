// The small window itself: where it goes, what its buttons do, and what becomes
// of it in Android's picture-in-picture and in the background.
import 'dart:async';

import 'package:audio_session/audio_session.dart' show AudioInterruptionEvent;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/anki/source_review_navigation.dart';
import 'package:fushi/src/media/playback_route_marks.dart';
import 'package:fushi/src/media/video/video_apple_chrome.dart';
import 'package:fushi/src/media/video/video_background_media_session.dart';
import 'package:fushi/src/media/video/video_live_mini_player.dart';
import 'package:fushi/src/media/video/video_live_mini_player_host.dart';
import 'package:fushi/src/models/audio_controller.dart';
import 'package:fushi/src/platform/mobile/android_picture_in_picture.dart';
import 'package:fushi/src/utils/adaptive/adaptive_platform.dart';
import 'package:fushi/src/utils/app_ui_scale.dart';
import 'package:fushi/src/utils/components/fading_chrome_gate.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi/src/utils/misc/channel_constants.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_live_stream.dart';

const Size _phone = Size(400, 800);

/// The four corners of [_phone] with a 24 status bar, a 16 gesture bar and the
/// app's navigation bar above that.
const Rect _topLeft = Rect.fromLTWH(12, 36, 180, 101.25);
const Rect _bottomLeft = Rect.fromLTWH(12, 606.75, 180, 101.25);
const Rect _bottomRight = Rect.fromLTWH(208, 606.75, 180, 101.25);

final Finder _overlay = find.byType(VideoLiveMiniPlayerOverlay);
final Finder _card = find
    .descendant(of: _overlay, matching: find.byType(PhysicalModel))
    .first;
Finder _button(String name) =>
    find.byKey(ValueKey<String>('video-live-mini-player-$name'));

/// Nobody calls, and no headphones are pulled out.
final class _Quiet implements VideoAudioFocus {
  @override
  Future<void> activate() async {}
  @override
  Stream<AudioInterruptionEvent> get interruptions =>
      const Stream<AudioInterruptionEvent>.empty();
  @override
  Stream<void> get becomingNoisy => const Stream<void>.empty();
}

/// Lets what just happened reach the window, and ends its animations.
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

void _leaveApp(WidgetTester tester) => <AppLifecycleState>[
  AppLifecycleState.inactive,
  AppLifecycleState.hidden,
  AppLifecycleState.paused,
].forEach(tester.binding.handleAppLifecycleStateChanged);

void _returnToApp(WidgetTester tester) => <AppLifecycleState>[
  AppLifecycleState.hidden,
  AppLifecycleState.inactive,
  AppLifecycleState.resumed,
].forEach(tester.binding.handleAppLifecycleStateChanged);

bool _controlsVisible(WidgetTester tester) =>
    tester.widget<FadingChromeGate>(find.byType(FadingChromeGate)).visible;

void main() {
  final GlobalKey<NavigatorState> navigator = GlobalKey<NavigatorState>();
  late VideoLiveMiniPlayerManager manager;
  late FakeLiveStream stream;
  late AudioController audio;
  late bool backgroundPlay;
  late int pageTaps;

  Future<void> pumpApp(
    WidgetTester tester, {
    bool apple = false,
    double uiScale = 1,
  }) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = _phone
      ..viewPadding = const FakeViewPadding(top: 24, bottom: 16);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        theme: ThemeData(
          extensions: <ThemeExtension<dynamic>>[
            FushiGlassTheme(FushiGlassMaterial.off, glassDesign: apple),
          ],
        ),
        builder: (BuildContext context, Widget? page) => FushiAppUiScale(
          scale: uiScale,
          child: Stack(
            children: <Widget>[
              page!,
              VideoLiveMiniPlayerOverlay(
                manager: manager,
                navigator: () => navigator.currentState,
                backgroundPlay: () => backgroundPlay,
                createBackgroundAudio: () => VideoBackgroundMediaSession(
                  seat: audio.seat(MediaSessionOwner.video),
                  handler: () async => null,
                  controls: VideoMediaSessionControls.of(audio),
                  fullNotification: () => true,
                  focus: _Quiet(),
                ),
              ),
            ],
          ),
        ),
        home: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => pageTaps++,
          child: const SizedBox.expand(),
        ),
      ),
    );
  }

  /// A test with a stream that is ready to be handed over. All of it is made
  /// inside of the test, where time is not real, and what is left of it ends
  /// with the test: the player has a timer of its own.
  void testPlayer(String name, Future<void> Function(WidgetTester) body) =>
      testWidgets(name, (WidgetTester tester) async {
        manager = VideoLiveMiniPlayerManager.forTesting(
          marks: PlaybackRouteMarks(),
          navigation: ExternalMediaNavigation.forTesting(),
        );
        stream = FakeLiveStream();
        audio = AudioController();
        backgroundPlay = false;
        pageTaps = 0;
        await body(tester);
        manager.close();
        await _settle(tester);
        stream.dispose();
      });

  Future<void> start(
    WidgetTester tester, {
    bool apple = false,
    double uiScale = 1,
  }) async {
    await pumpApp(tester, apple: apple, uiScale: uiScale);
    manager.start(stream.session);
    await _settle(tester);
  }

  group('the layout', () {
    VideoLiveMiniPlayerLayout layout({
      Size window = _phone,
      EdgeInsets safeInsets = const EdgeInsets.only(top: 24, bottom: 16),
      double keyboard = 0,
    }) => VideoLiveMiniPlayerLayout.of(
      window: window,
      safeInsets: safeInsets,
      navBarHeight: 64,
      keyboardInset: keyboard,
    );

    test('keeps the corners clear of the system and the navigation bar', () {
      expect(layout().at(Alignment.topLeft), _topLeft);
      expect(layout().at(Alignment.bottomLeft), _bottomLeft);
      expect(layout().at(Alignment.bottomRight), _bottomRight);
      final Rect sideways = layout(
        window: const Size(800, 360),
        safeInsets: const EdgeInsets.only(left: 40),
      ).at(Alignment.bottomLeft);
      expect(sideways.left, 52);
      expect(sideways.bottom, 360 - 64 - 12);
    });

    test('goes above an open keyboard, which covers the navigation bar', () {
      expect(
        layout(keyboard: 300).at(Alignment.bottomRight).bottom,
        800 - 300 - 12,
      );
    });

    test('shrinks the card in a window that is too small for it', () {
      final VideoLiveMiniPlayerLayout narrow = layout(
        window: const Size(120, 400),
      );
      expect(narrow.card, const Size(96, 54));
      final VideoLiveMiniPlayerLayout none = layout(window: const Size(20, 20));
      expect(none.card, Size.zero);
      expect(none.within(_topLeft).size, Size.zero);
    });

    test('never lets a drag leave the window', () {
      final Rect inside = _bottomRight.shift(const Offset(-30, -40));
      expect(layout().within(inside), inside);
      expect(
        layout().within(_bottomRight.shift(const Offset(500, 500))),
        _bottomRight,
      );
      expect(
        layout().within(_bottomRight.shift(const Offset(-5000, -5000))),
        _topLeft,
      );
    });

    test('takes the nearest corner, or the one it is thrown at', () {
      expect(
        layout().cornerFor(
          _bottomRight.shift(const Offset(-20, -20)),
          Offset.zero,
        ),
        Alignment.bottomRight,
      );
      expect(
        layout().cornerFor(
          _bottomRight.shift(const Offset(-120, 0)),
          Offset.zero,
        ),
        Alignment.bottomLeft,
      );
      expect(
        layout().cornerFor(_bottomRight, const Offset(0, -4000)),
        Alignment.topRight,
      );
    });
  });

  group('the card', () {
    testPlayer('is there while a stream plays, and only itself is touched', (
      WidgetTester tester,
    ) async {
      await pumpApp(tester);
      expect(
        find.descendant(of: _overlay, matching: find.byType(PhysicalModel)),
        findsNothing,
      );
      manager.start(stream.session);
      await _settle(tester);
      expect(tester.getRect(_card), _bottomRight);

      await tester.tapAt(const Offset(100, 300));
      expect(pageTaps, 1, reason: 'the page underneath stays in use');
      await tester.tapAt(_bottomRight.bottomLeft + const Offset(20, -10));
      expect(pageTaps, 1);

      manager.close();
      await _settle(tester);
      expect(
        find.descendant(of: _overlay, matching: find.byType(PhysicalModel)),
        findsNothing,
      );
      expect(stream.ended, isTrue);
    });

    testPlayer('has the same size whatever the scale of the interface', (
      WidgetTester tester,
    ) async {
      await start(tester, uiScale: 1.5);
      final Rect card = tester.getRect(_card);
      expect(card.width, moreOrLessEquals(180, epsilon: 0.01));
      expect(card.right, moreOrLessEquals(388, epsilon: 0.01));
      // The navigation bar is scaled, so there is more of it to clear.
      expect(card.bottom, moreOrLessEquals(800 - 16 - 96 - 12, epsilon: 0.01));
    });

    testPlayer('follows the finger and glides into a corner', (
      WidgetTester tester,
    ) async {
      await start(tester);
      final TestGesture finger = await tester.startGesture(_bottomRight.center);
      await finger.moveBy(const Offset(0, -40));
      await tester.pump();
      final Rect held = tester.getRect(_card);
      await finger.moveBy(const Offset(-50, -100));
      await tester.pump();
      expect(tester.getRect(_card), held.shift(const Offset(-50, -100)));
      await finger.moveBy(const Offset(-5000, -5000));
      await tester.pump();
      expect(tester.getRect(_card), _topLeft);
      await finger.moveBy(const Offset(5000, 5000));
      await tester.pump();
      expect(
        tester.getRect(_card),
        held.shift(const Offset(-50, -100)),
        reason: 'it is still where the finger holds it',
      );
      await finger.moveBy(const Offset(-100, -400));
      await finger.up();
      await _settle(tester);
      expect(tester.getRect(_card), _topLeft);
      expect(_controlsVisible(tester), isTrue, reason: 'a drag is not a tap');
    });

    testPlayer('goes where it is thrown', (WidgetTester tester) async {
      await start(tester);
      await tester.flingFrom(_bottomRight.center, const Offset(-60, 0), 2000);
      await _settle(tester);
      expect(tester.getRect(_card), _bottomLeft);
    });
  });

  group('the controls', () {
    testPlayer('go away by themselves and come back with a tap', (
      WidgetTester tester,
    ) async {
      await start(tester);
      expect(_controlsVisible(tester), isTrue);
      await tester.pump(const Duration(seconds: 3));
      expect(_controlsVisible(tester), isFalse);

      // The button is not there for a finger while it cannot be seen.
      await tester.tapAt(_bottomRight.center);
      await tester.pump();
      expect(stream.mpv.calls, isEmpty);
      expect(_controlsVisible(tester), isTrue);

      final Offset empty = _bottomRight.bottomLeft + const Offset(20, -10);
      await tester.tapAt(empty);
      await tester.pump();
      expect(_controlsVisible(tester), isFalse);
      await tester.tapAt(empty);
      await tester.pump();
      expect(_controlsVisible(tester), isTrue);
    });

    testPlayer('stay while the stream is paused', (WidgetTester tester) async {
      await start(tester);
      expect(find.byIcon(FushiIcons.pause), findsOneWidget);
      await tester.tap(_button('play'));
      await _settle(tester);
      expect(stream.mpv.calls, <String>['pause']);
      expect(find.byIcon(FushiIcons.play), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      expect(_controlsVisible(tester), isTrue);

      await tester.tap(_button('play'));
      await _settle(tester);
      expect(stream.controller.isPlaying, isTrue);
      await tester.pump(const Duration(seconds: 5));
      expect(_controlsVisible(tester), isFalse);
    });

    testPlayer('stay for a screen reader', (WidgetTester tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(accessibleNavigation: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await start(tester);
      await tester.pump(const Duration(seconds: 5));
      expect(_controlsVisible(tester), isTrue);
    });

    testPlayer('open the page of the stream again', (
      WidgetTester tester,
    ) async {
      await start(tester);
      await tester.tap(_button('expand'));
      await _settle(tester);
      expect(stream.reopenedOn, <NavigatorState>[navigator.currentState!]);
      expect(manager.isActive, isFalse);
      expect(stream.mpv.calls, isEmpty);
      expect(
        find.descendant(of: _overlay, matching: find.byType(PhysicalModel)),
        findsNothing,
      );
    });

    testPlayer('end the stream', (WidgetTester tester) async {
      await start(tester);
      await tester.tap(_button('close'));
      await _settle(tester);
      expect(manager.isActive, isFalse);
      expect(stream.ended, isTrue);
    });

    testPlayer('offer to ask again for a stream that is over', (
      WidgetTester tester,
    ) async {
      await start(tester);
      stream.mpv.emit(playing: false, completed: true);
      await _settle(tester);
      expect(find.byIcon(FushiIcons.refresh), findsOneWidget);
      await tester.tap(_button('play'));
      await _settle(tester);
      expect(stream.client.asked, <String>[stream.id]);
      expect(stream.mpv.opened.single.uri, kFakeRenewedAddress);
      expect(find.byIcon(FushiIcons.pause), findsOneWidget);
    });

    testPlayer('are glass in the Apple design, and work the same', (
      WidgetTester tester,
    ) async {
      await start(tester, apple: true);
      expect(find.byType(VideoGlassCircleButton), findsNWidgets(3));
      await tester.tap(_button('play'));
      await _settle(tester);
      expect(stream.mpv.calls, <String>['pause']);
      await tester.tap(_button('close'));
      await _settle(tester);
      expect(stream.ended, isTrue);
    });
  });

  group("in Android's picture-in-picture", () {
    late List<MethodCall> calls;

    List<bool> armed() => calls
        .where((MethodCall call) => call.method == 'setAutoEnter')
        .map(
          (MethodCall call) =>
              (call.arguments as Map<Object?, Object?>)['enabled']! as bool,
        )
        .toList();

    setUp(() {
      calls = <MethodCall>[];
      AndroidPictureInPicture.resetForTesting();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(FushiChannels.pictureInPicture, (
            MethodCall call,
          ) async {
            calls.add(call);
            return call.method == 'isSupported' ? true : null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(FushiChannels.pictureInPicture, null);
      AndroidPictureInPicture.resetForTesting();
    });

    testPlayer('leaving the app opens the window only while it plays', (
      WidgetTester tester,
    ) async {
      expect(await AndroidPictureInPicture.isSupported(), isTrue);
      await start(tester);
      expect(armed(), <bool>[true]);
      stream.mpv.emit(playing: false);
      await _settle(tester);
      expect(armed(), <bool>[true, false]);
      stream.mpv.emit(playing: true);
      await _settle(tester);
      manager.close();
      await _settle(tester);
      expect(armed(), <bool>[true, false, true, false]);
    });

    testPlayer('a stream that comes before the system was asked asks it', (
      WidgetTester tester,
    ) async {
      final Completer<bool> answer = Completer<bool>();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        FushiChannels.pictureInPicture,
        (MethodCall call) async {
          calls.add(call);
          return call.method == 'isSupported' ? await answer.future : null;
        },
      );
      await pumpApp(tester);
      await _settle(tester);
      expect(calls, isEmpty, reason: 'nothing plays yet');

      manager.start(stream.session);
      await _settle(tester);
      expect(calls.map((MethodCall call) => call.method), <String>[
        'isSupported',
      ]);
      answer.complete(true);
      await _settle(tester);
      expect(armed(), <bool>[true]);
    });

    testPlayer('it stays closed for who only wants the sound', (
      WidgetTester tester,
    ) async {
      expect(await AndroidPictureInPicture.isSupported(), isTrue);
      backgroundPlay = true;
      await start(tester);
      expect(armed(), isNot(contains(true)));
    });

    testPlayer('the picture fills the window, with nothing on top of it', (
      WidgetTester tester,
    ) async {
      await start(tester);
      AndroidPictureInPicture.debugHandleModeChanged(true);
      tester.view.physicalSize = const Size(320, 180);
      await tester.pump();
      await tester.pump();
      expect(
        tester.getRect(_card),
        Offset.zero & const Size(320, 180),
        reason: 'at once: the window does not wait for an animation',
      );
      expect(
        tester.widget<PhysicalModel>(_card).borderRadius,
        BorderRadius.zero,
      );
      expect(_controlsVisible(tester), isFalse);
      await tester.tapAt(const Offset(160, 90));
      await _settle(tester);
      expect(stream.mpv.calls, isEmpty);

      // The button of the window, which the system draws.
      AndroidPictureInPicture.debugHandleAction('playPause');
      await _settle(tester);
      expect(stream.mpv.calls, <String>['pause']);
      expect(_controlsVisible(tester), isFalse);

      AndroidPictureInPicture.debugHandleModeChanged(false);
      tester.view.physicalSize = _phone;
      await _settle(tester);
      expect(tester.getRect(_card), _bottomRight);
      expect(_controlsVisible(tester), isTrue, reason: 'it is paused');
    });

    testPlayer('it goes on in the window and pauses when that is closed', (
      WidgetTester tester,
    ) async {
      await start(tester);
      AndroidPictureInPicture.debugHandleModeChanged(true);
      await _settle(tester);
      _leaveApp(tester);
      await tester.pump();
      expect(stream.mpv.calls, isEmpty);

      AndroidPictureInPicture.debugHandleModeChanged(false);
      await tester.pump();
      expect(stream.mpv.calls, <String>['pause']);
      _returnToApp(tester);
      await _settle(tester);
      expect(stream.controller.isPlaying, isTrue);
    });
  });

  group('in the background', () {
    testPlayer('it pauses, and goes on when the app is back', (
      WidgetTester tester,
    ) async {
      await start(tester);
      _leaveApp(tester);
      await tester.pump();
      expect(stream.mpv.calls, <String>['pause']);
      _returnToApp(tester);
      await _settle(tester);
      expect(stream.mpv.calls, <String>['pause', 'play']);
    });

    testPlayer('a stream the viewer has paused stays paused', (
      WidgetTester tester,
    ) async {
      await start(tester);
      stream.mpv.emit(playing: false);
      await _settle(tester);
      _leaveApp(tester);
      await tester.pump();
      _returnToApp(tester);
      await _settle(tester);
      expect(stream.mpv.calls, isEmpty);
    });

    testPlayer('its sound goes on for who wants that, without its picture', (
      WidgetTester tester,
    ) async {
      backgroundPlay = true;
      await start(tester);
      _leaveApp(tester);
      await tester.pump();
      expect(stream.mpv.calls, <String>['vid=no']);
      expect(stream.controller.isPlaying, isTrue);
      expect(audio.sessionOwner.value, MediaSessionOwner.video);

      _returnToApp(tester);
      await _settle(tester);
      expect(stream.mpv.calls, <String>['vid=no', 'vid=auto']);
      expect(audio.sessionOwner.value, MediaSessionOwner.none);
    });

    testPlayer('a stream that ends there gives the media controls back', (
      WidgetTester tester,
    ) async {
      backgroundPlay = true;
      await start(tester);
      _leaveApp(tester);
      await tester.pump();
      expect(audio.sessionOwner.value, MediaSessionOwner.video);
      manager.close();
      await tester.pump();
      expect(audio.sessionOwner.value, MediaSessionOwner.none);
      _returnToApp(tester);
      await _settle(tester);
      expect(stream.ended, isTrue);
    });
  });
}
