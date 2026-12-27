// The stream that goes on without its page: who holds it, what ends it, and
// that it changes hands without being stopped or opened again.
import 'dart:async';

import 'package:flutter/foundation.dart' show DebugPrintCallback;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/anki/source_review_navigation.dart';
import 'package:fushi/src/media/playback_route_marks.dart';
import 'package:fushi/src/media/video/video_live_mini_player.dart';

import 'fake_live_stream.dart';

/// Lets the manager tell its listeners, and draws the frame that asks for.
Future<void> _told(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
}

Route<void> _route() => PageRouteBuilder<void>(
  pageBuilder: (_, _, _) => const SizedBox.expand(),
  transitionDuration: Duration.zero,
  reverseTransitionDuration: Duration.zero,
);

void main() {
  late PlaybackRouteMarks marks;
  late ExternalMediaNavigation navigation;
  late VideoLiveMiniPlayerManager manager;
  late FakeLiveStream stream;

  /// A test with a stream in play. All of it is made inside of the test, where
  /// time is not real, and what is left of it ends with the test: the player
  /// has a timer of its own.
  void testStream(String name, Future<void> Function(WidgetTester) body) =>
      testWidgets(name, (WidgetTester tester) async {
        marks = PlaybackRouteMarks();
        navigation = ExternalMediaNavigation.forTesting();
        manager = VideoLiveMiniPlayerManager.forTesting(
          marks: marks,
          navigation: navigation,
        );
        stream = FakeLiveStream();
        await body(tester);
        manager.close();
        await _told(tester);
        stream.dispose();
      });

  group('a stream', () {
    testStream('comes in as it plays, and is told of later', (
      WidgetTester tester,
    ) async {
      int told = 0;
      manager.addListener(() => told++);
      expect(manager.isActive, isFalse);

      manager.start(stream.session);
      expect(manager.isActive, isTrue);
      expect(manager.session, same(stream.session));
      expect(told, 0, reason: 'a page may be in the middle of a build');
      await _told(tester);
      expect(told, 1);
      expect(stream.mpv.calls, isEmpty);
      expect(stream.controller.isPlaying, isTrue);
    });

    testStream('goes back to its page as it plays', (
      WidgetTester tester,
    ) async {
      final GlobalKey<NavigatorState> navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Navigator(key: navigator, onGenerateRoute: (_) => _route()),
        ),
      );
      manager.start(stream.session);
      await _told(tester);

      expect(manager.expand(navigator.currentState!, onlyId: 'other'), isFalse);
      expect(manager.isActive, isTrue);
      expect(stream.reopenedOn, isEmpty);

      expect(
        manager.expand(navigator.currentState!, onlyId: stream.id),
        isTrue,
      );
      expect(manager.isActive, isFalse);
      expect(stream.reopenedOn, <NavigatorState>[navigator.currentState!]);
      await _told(tester);
      expect(stream.mpv.calls, isEmpty, reason: 'neither stopped nor reopened');
      expect(stream.ended, isFalse);
      expect(stream.chat.disposed, isFalse);
      expect(stream.client.asked, isEmpty);
      expect(stream.controller.onResumeLive, isNull);
      expect(stream.controller.onLiveReopenFailed, isNull);
      expect(manager.expand(navigator.currentState!), isFalse);

      // It is the page's now: nothing that happens here ends it.
      manager.close();
      marks.mark(_route());
      await _told(tester);
      expect(stream.ended, isFalse);
    });

    testStream('falls silent at once and is let go of after its last frame', (
      WidgetTester tester,
    ) async {
      manager.start(stream.session);
      await _told(tester);
      bool? disposedWhenTold;
      manager.addListener(() => disposedWhenTold = stream.mpv.disposed);

      manager.close();
      expect(manager.isActive, isFalse);
      expect(stream.mpv.calls, <String>['pause']);
      expect(stream.chat.disposed, isTrue, reason: 'the channel is left');
      expect(stream.mpv.disposed, isFalse, reason: 'its picture is on screen');
      await _told(tester);
      expect(disposedWhenTold, isFalse);
      expect(stream.ended, isTrue);

      manager.close();
      await _told(tester);
      expect(stream.mpv.calls, <String>['pause']);
    });

    testStream('ends for the next one', (WidgetTester tester) async {
      final FakeLiveStream next = FakeLiveStream('fake:live:beta');
      manager
        ..start(stream.session)
        ..start(next.session);
      await _told(tester);
      expect(manager.session, same(next.session));
      expect(stream.ended, isTrue);
      expect(next.ended, isFalse);
      expect(next.controller.isPlaying, isTrue);
      manager.close();
      await _told(tester);
      expect(next.ended, isTrue);
    });
  });

  group('something else that plays', () {
    testStream('ends it, its own page on the way out does not', (
      WidgetTester tester,
    ) async {
      final Route<void> ownPage = _route();
      marks.mark(ownPage);
      manager.start(stream.session);
      marks.unmark(ownPage);
      expect(manager.isActive, isTrue);

      marks.mark(_route());
      expect(manager.isActive, isFalse);
      await _told(tester);
      expect(stream.ended, isTrue);
    });

    testStream('from outside of the app ends it with the page in front', (
      WidgetTester tester,
    ) async {
      manager.start(stream.session);
      final Object page = Object();
      bool pageCloses = false;
      navigation.register(page, () async => pageCloses);

      expect(await navigation.closeActive(), isFalse);
      expect(manager.isActive, isTrue, reason: 'nothing else opens');

      pageCloses = true;
      expect(await navigation.closeActive(), isTrue);
      expect(manager.isActive, isFalse);
      await _told(tester);
      expect(stream.ended, isTrue);
    });
  });

  group('the play button', () {
    testStream('pauses, and plays from the live edge', (
      WidgetTester tester,
    ) async {
      manager.start(stream.session);
      await _told(tester);
      stream.mpv.emit(playing: false);
      manager.togglePlayback();
      await _told(tester);
      expect(stream.mpv.calls, <String>['open']);
      expect(stream.mpv.opened.single.uri, kFakeLiveAddress);
      expect(stream.client.asked, isEmpty);

      manager.togglePlayback();
      await _told(tester);
      expect(stream.mpv.calls, <String>['open', 'pause']);
    });

    testStream('gets a new address for one that runs out', (
      WidgetTester tester,
    ) async {
      stream.client.streamExpiresAt = DateTime.now().add(
        const Duration(seconds: 5),
      );
      manager.start(stream.session);
      stream.mpv.emit(playing: false);
      manager.togglePlayback();
      await _told(tester);
      expect(stream.client.asked, <String>[stream.id]);
      expect(stream.mpv.calls, <String>['open']);
      expect(stream.mpv.opened.single.uri, kFakeRenewedAddress);
      expect(stream.mpv.opened.single.httpHeaders, <String, String>{
        'Referer': 'https://player.example/',
      });
      expect(stream.session.needsRenewal, isFalse);
    });

    testStream('does nothing while an address is on its way', (
      WidgetTester tester,
    ) async {
      final Completer<String> address = Completer<String>();
      stream.client.answer = () => address.future;
      manager.start(stream.session);
      stream.controller.onLiveReopenFailed!();
      expect(stream.session.renewing, isTrue);
      manager
        ..togglePlayback()
        ..togglePlayback();
      await _told(tester);
      expect(stream.mpv.calls, isEmpty);
      expect(stream.client.asked, hasLength(1));

      address.complete(kFakeRenewedAddress);
      await _told(tester);
      expect(stream.session.renewing, isFalse);
      expect(stream.mpv.calls, <String>['open']);
    });
  });

  group('an address that no longer opens', () {
    testStream('is replaced once, then the stream is over', (
      WidgetTester tester,
    ) async {
      manager.start(stream.session);
      stream.controller.onLiveReopenFailed!();
      await _told(tester);
      expect(stream.client.asked, hasLength(1));
      expect(stream.session.failed, isFalse);

      int told = 0;
      manager.addListener(() => told++);
      stream.controller.onLiveReopenFailed!();
      await _told(tester);
      expect(stream.client.asked, hasLength(1));
      expect(stream.session.failed, isTrue);
      expect(told, 1);

      // The viewer can still ask for it again.
      manager.togglePlayback();
      await _told(tester);
      expect(stream.client.asked, hasLength(2));
      expect(stream.session.failed, isFalse);
      expect(stream.controller.isPlaying, isTrue);
    });

    testStream('and has no successor ends the stream without a trace of it', (
      WidgetTester tester,
    ) async {
      final List<String?> printed = <String?>[];
      final DebugPrintCallback original = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) => printed.add(message);
      stream.client.answer = () async =>
          throw StateError('refused https://video.example/x?token=secret');
      manager.start(stream.session);
      stream.controller.onLiveReopenFailed!();
      await _told(tester);
      debugPrint = original;
      expect(stream.session.failed, isTrue);
      expect(stream.session.renewing, isFalse);
      expect(stream.mpv.calls, isEmpty);
      expect(printed.join('\n'), contains('StateError'));
      expect(printed.join('\n'), isNot(contains('secret')));
    });

    testStream('gets its chance again with every resume', (
      WidgetTester tester,
    ) async {
      manager.start(stream.session);
      stream.controller.onLiveReopenFailed!();
      await _told(tester);
      stream.mpv.emit(playing: false);
      manager.togglePlayback();
      await _told(tester);
      stream.controller.onLiveReopenFailed!();
      await _told(tester);
      expect(stream.client.asked, hasLength(2));
      expect(stream.session.failed, isFalse);
    });
  });

  testStream('a broadcast that ends says so and can be asked for again', (
    WidgetTester tester,
  ) async {
    manager.start(stream.session);
    stream.mpv.emit(playing: false, completed: true);
    await _told(tester);
    expect(stream.session.failed, isTrue);
    expect(stream.session.needsRenewal, isTrue);
    expect(manager.isActive, isTrue);
  });

  testStream('an address that comes too late touches nothing', (
    WidgetTester tester,
  ) async {
    final GlobalKey<NavigatorState> navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Navigator(key: navigator, onGenerateRoute: (_) => _route()),
      ),
    );
    final Completer<String> address = Completer<String>();
    stream.client.answer = () => address.future;
    manager.start(stream.session);
    stream.controller.onLiveReopenFailed!();
    manager.expand(navigator.currentState!);
    expect(
      stream.session.needsRenewal,
      isTrue,
      reason: 'the page asks for the address itself',
    );
    address.complete(kFakeRenewedAddress);
    await _told(tester);
    expect(stream.mpv.calls, isEmpty);
    expect(stream.controller.mediaUri, kFakeLiveAddress);

    final FakeLiveStream closed = FakeLiveStream('fake:live:beta');
    final Completer<String> late = Completer<String>();
    closed.client.answer = () => late.future;
    manager.start(closed.session);
    closed.controller.onLiveReopenFailed!();
    manager.close();
    await _told(tester);
    late.complete(kFakeRenewedAddress);
    await _told(tester);
    expect(closed.mpv.calls, <String>['pause']);
    expect(closed.ended, isTrue);
  });
}
