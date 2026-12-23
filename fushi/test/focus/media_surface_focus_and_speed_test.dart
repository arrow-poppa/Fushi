import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/focus/fushi_focus_controller.dart';
import 'package:fushi/src/focus/page_focus_ownership.dart';
import 'package:fushi/src/media/audiobook/audiobook_controller.dart';
import 'package:fushi/src/media/audiobook/text_leads_page_stop.dart';
import 'package:fushi/src/utils/components/fushi_focus_ring.dart';
import 'package:fushi_audio/fushi_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PageFocusOwnership media-surface suppression', () {
    testWidgets(
      'FushiFocusRing suppresses ring for PageFocusOwnership nodes even <92% '
      'of viewport (sidebar push-aside & portrait), while ringing real buttons',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1000, 600);
        addTearDown(tester.view.reset);

        final FocusManager fm = FocusManager.instance;
        final FocusHighlightStrategy prevStrategy = fm.highlightStrategy;
        fm.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
        addTearDown(() => fm.highlightStrategy = prevStrategy);

        final FocusNode videoNode = FocusNode(debugLabel: 'videoSurface');
        final FocusNode buttonNode = FocusNode(debugLabel: 'realButton');
        addTearDown(() {
          videoNode.dispose();
          buttonNode.dispose();
        });

        // Constructing PageFocusOwnership marks videoNode as a media surface.
        final PageFocusOwnership ownership = PageFocusOwnership(
          node: videoNode,
          canOwn: (_) => true,
        );
        expect(isMediaSurfaceFocusNode(videoNode), isTrue);
        expect(isMediaSurfaceFocusNode(buttonNode), isFalse);

        // Simulate push-aside sidebar shrinking video surface to 60% width
        // (well below the legacy 92% width/height fallback threshold).
        double surfaceWidth = 600;
        double surfaceHeight = 600;
        late StateSetter setLayout;

        await tester.pumpWidget(
          MaterialApp(
            home: FushiFocusRoot(
              child: FushiFocusRing(
                enabled: true,
                child: StatefulBuilder(
                  builder: (BuildContext context, StateSetter setState) {
                    setLayout = setState;
                    return Stack(
                      children: <Widget>[
                        Positioned(
                          left: 0,
                          top: 0,
                          width: surfaceWidth,
                          height: surfaceHeight,
                          child: Focus(
                            focusNode: videoNode,
                            autofocus: true,
                            child: const SizedBox.expand(),
                          ),
                        ),
                        Positioned(
                          right: 40,
                          top: 40,
                          width: 120,
                          height: 48,
                          child: Focus(
                            focusNode: buttonNode,
                            child: const SizedBox.expand(),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(ownership.reclaim(FocusReclaimCause.contentReady), isTrue);
        await tester.pump();
        await tester.pump();
        expect(videoNode.hasPrimaryFocus, isTrue);

        // No ring overlay painted for push-aside 60% x 100% media surface.
        final Finder ringIndicator = find.descendant(
          of: find.byType(FushiFocusRing),
          matching: find.byWidgetPredicate(
            (Widget w) =>
                w is DecoratedBox &&
                w.decoration is BoxDecoration &&
                (w.decoration as BoxDecoration).border != null,
          ),
        );
        expect(
          ringIndicator,
          findsNothing,
          reason: 'Media surface (<92% width) must not show FushiFocusRing',
        );

        // Simulate portrait video layout: 100% width x 30% height.
        setLayout(() {
          surfaceWidth = 1000;
          surfaceHeight = 180;
        });
        await tester.pump();
        await tester.pump();
        expect(videoNode.hasPrimaryFocus, isTrue);
        expect(
          ringIndicator,
          findsNothing,
          reason: 'Media surface (<92% height) must not show FushiFocusRing',
        );

        // Real button focus must still draw FushiFocusRing normally.
        buttonNode.requestFocus();
        await tester.pump();
        await tester.pump();
        await tester.pump();
        expect(buttonNode.hasPrimaryFocus, isTrue);
        expect(
          ringIndicator,
          findsOneWidget,
          reason: 'Real focused buttons must keep receiving FushiFocusRing',
        );
      },
    );

    testWidgets(
      'focusAtGlobalPosition (Option B) ignores PageFocusOwnership nodes and '
      'still lands on real buttons',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(800, 600);
        addTearDown(tester.view.reset);

        late FushiFocusController focus;
        final FocusNode readerNode = FocusNode(debugLabel: 'readerSurface');
        final FocusNode buttonNode = FocusNode(debugLabel: 'menuButton');
        addTearDown(() {
          readerNode.dispose();
          buttonNode.dispose();
        });

        PageFocusOwnership(node: readerNode, canOwn: (_) => true);

        await tester.pumpWidget(
          MaterialApp(
            home: FushiFocusRoot(
              child: Builder(
                builder: (BuildContext context) {
                  focus = FushiFocusRoot.controllerOf(context);
                  return Stack(
                    children: <Widget>[
                      Positioned.fill(
                        child: Focus(
                          focusNode: readerNode,
                          child: const SizedBox.expand(),
                        ),
                      ),
                      Positioned(
                        left: 600,
                        top: 40,
                        width: 120,
                        height: 48,
                        child: Focus(
                          focusNode: buttonNode,
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump();

        // Cursor directly over the reader surface, far (>160dp) from buttonNode.
        final FushiCursorFocusResult surfaceResult = focus
            .focusAtGlobalPosition(const Offset(100, 300));
        expect(surfaceResult, FushiCursorFocusResult.none);
        expect(readerNode.hasPrimaryFocus, isFalse);

        // Cursor directly over the real button lands cleanly.
        final FushiCursorFocusResult buttonResult = focus.focusAtGlobalPosition(
          const Offset(650, 64),
        );
        expect(buttonResult, FushiCursorFocusResult.landed);
        await tester.pump();
        expect(buttonNode.hasPrimaryFocus, isTrue);
      },
    );

    test(
      'reader_fushi_page.dart no longer renders legacy giant focus border',
      () {
        final String src = File(
          'lib/src/pages/implementations/reader_fushi_page.dart',
        ).readAsStringSync();
        expect(
          src.contains('On-screen focus indicator for the "reading content"'),
          isFalse,
        );
        expect(
          src.contains(
            'if (_readerContentReady && !_lyricsMode)\n'
            '                            Positioned.fill(',
          ),
          isFalse,
        );
      },
    );
  });

  group('Audiobook setSpeed responsiveness and safety', () {
    test(
      'dispatches setSpeed immediately on rapid toggles, coalesces '
      'onSpeedPersist to final value, and flushes pending persist on dispose',
      () async {
        final _SpeedRecordingJustAudioPlatform platform =
            _installSpeedRecordingPlatform();
        final List<double> persisted = <double>[];

        final AudiobookPlayerController controller = AudiobookPlayerController(
          positionPollPeriod: const Duration(hours: 1),
          speedPersistDebounce: const Duration(milliseconds: 80),
        );
        controller.onSpeedPersist = (double speed) async {
          persisted.add(speed);
        };
        await controller.load(
          audiobook: _dummyAudiobook(),
          audioFiles: <File>[
            File('${Directory.systemTemp.path}/speed-test-1.mp3'),
          ],
        );
        await controller.play();
        platform.player!.speeds.clear();

        // Rapid toggles 0.5 -> 1.0 -> 0.5 -> 1.0 -> 0.5.
        await controller.setSpeed(0.5);
        await controller.setSpeed(1.0);
        await controller.setSpeed(0.5);
        await controller.setSpeed(1.0);
        await controller.setSpeed(0.5);

        expect(
          platform.player!.speeds,
          <double>[0.5, 1.0, 0.5, 1.0, 0.5],
          reason: 'Every speed toggle must reach the audio engine immediately',
        );
        expect(
          persisted,
          isEmpty,
          reason: 'Rapid toggles must coalesce DB persistence',
        );

        // After debounce expires, only the final value is persisted once.
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(persisted, <double>[0.5]);

        // Toggle again and dispose immediately before debounce fires.
        await controller.setSpeed(1.0);
        expect(persisted, <double>[0.5]);
        controller.dispose();
        await Future<void>.delayed(Duration.zero);
        expect(persisted, <double>[
          0.5,
          1.0,
        ], reason: 'dispose() must flush pending speed persistence');
      },
    );

    test(
      'setSpeed cancels an armed _pageStopTimer so slowing down near page end '
      'does not pause prematurely',
      () async {
        _installSpeedRecordingPlatform();
        final AudiobookPlayerController controller = AudiobookPlayerController(
          positionPollPeriod: const Duration(hours: 1),
        );
        addTearDown(controller.dispose);
        await controller.load(
          audiobook: _dummyAudiobook(),
          audioFiles: <File>[
            File('${Directory.systemTemp.path}/speed-test-2.mp3'),
          ],
        );

        final List<AudioCue> cues = <AudioCue>[
          _cue(0, 0, 900),
          _cue(1, 1000, 1500),
        ];
        controller.setChapterCues(cues);
        controller.setTextLeadsRequested(true);
        await controller.play();
        await controller.onReaderPageBounds(
          TextLeadsPageBounds(first: cues[0], last: cues[1]),
        );

        // Arm _pageStopTimer with 40 ms remaining at 1.0x.
        expect(controller.textLeadsPageStopTickForTesting(1460), isFalse);
        // Slow down immediately: the old 40 ms timer must be canceled.
        await controller.setSpeed(0.5);

        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(
          controller.isPlaying,
          isTrue,
          reason: 'Old page-stop timer armed at 1.0x must not fire after 0.5x',
        );
        expect(controller.pausedAtPageEnd, isFalse);
      },
    );
  });

  group('Video speed toggle fast path', () {
    test(
      'setSpeed checks _syncAudioSpdif synchronously before setRate, _setSpeed '
      'calls controller before rebuild, and _toggleCustomSpeed shows OSD immediately',
      () {
        final String controllerSrc = File(
          'lib/src/media/video/video_player_controller.dart',
        ).readAsStringSync();
        final int setSpeedStart = controllerSrc.indexOf(
          'Future<void> setSpeed(double rate)',
        );
        expect(setSpeedStart, isNonNegative);
        final int setSpeedEnd = controllerSrc.indexOf('\n  }\n', setSpeedStart);
        final String setSpeedBody = controllerSrc.substring(
          setSpeedStart,
          setSpeedEnd,
        );
        expect(
          setSpeedBody,
          contains('final Future<void>? spdifFuture = _syncAudioSpdif();'),
        );
        expect(setSpeedBody, contains('if (spdifFuture != null)'));
        expect(setSpeedBody, contains('await _player?.setRate(rate);'));

        final String speedPartSrc = File(
          'lib/src/pages/implementations/video_fushi/speed.part.dart',
        ).readAsStringSync();
        final int pageSetSpeedIdx = speedPartSrc.indexOf(
          'final Future<void>? speedOp = _controller?.setSpeed(clamped);',
        );
        final int pageRebuildIdx = speedPartSrc.indexOf(
          'if (rebuild && mounted) _rebuild(() {});',
          pageSetSpeedIdx,
        );
        expect(pageSetSpeedIdx, isNonNegative);
        expect(pageRebuildIdx, greaterThan(pageSetSpeedIdx));

        final int toggleStart = speedPartSrc.indexOf(
          'Future<void> _toggleCustomSpeed()',
        );
        final int toggleEnd = speedPartSrc.indexOf('\n  }\n', toggleStart);
        final String toggleBody = speedPartSrc.substring(
          toggleStart,
          toggleEnd,
        );
        final int showOsdIdx = toggleBody.indexOf('_showOsd(');
        final int awaitOpIdx = toggleBody.indexOf('await op;');
        expect(showOsdIdx, isNonNegative);
        expect(awaitOpIdx, greaterThan(showOsdIdx));
        // A stream without speed control must not show a speed notice.
        final int gateIdx = toggleBody.indexOf(
          'if (_mediaCapabilities?.canChangeSpeed == false) return;',
        );
        expect(gateIdx, isNonNegative);
        expect(gateIdx, lessThan(showOsdIdx));
      },
    );
  });
}

Audiobook _dummyAudiobook() => Audiobook()
  ..bookKey = 'speed-test'
  ..audioPaths = const <String>[]
  ..audioRoot = null
  ..alignmentFormat = 'srt'
  ..alignmentPath = '';

AudioCue _cue(int index, int startMs, int endMs) => AudioCue()
  ..bookKey = 'speed-test'
  ..chapterHref = 'chapter'
  ..sentenceIndex = index
  ..textFragmentId = 'cue-$index'
  ..text = 'cue-$index'
  ..startMs = startMs
  ..endMs = endMs
  ..audioFileIndex = 0;

_SpeedRecordingJustAudioPlatform _installSpeedRecordingPlatform() {
  const MethodChannel audioSessionChannel = MethodChannel(
    'com.ryanheise.audio_session',
  );
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(audioSessionChannel, (_) async => null);
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(audioSessionChannel, null);
  });
  final JustAudioPlatform previous = JustAudioPlatform.instance;
  final _SpeedRecordingJustAudioPlatform fake =
      _SpeedRecordingJustAudioPlatform();
  JustAudioPlatform.instance = fake;
  addTearDown(() {
    JustAudioPlatform.instance = previous;
  });
  return fake;
}

class _SpeedRecordingJustAudioPlatform extends JustAudioPlatform {
  _SpeedRecordingAudioPlayer? player;

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    player = _SpeedRecordingAudioPlayer(request.id);
    return player!;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async {
    await player?.dispose(DisposeRequest());
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) async {
    await player?.dispose(DisposeRequest());
    return DisposeAllPlayersResponse();
  }
}

class _SpeedRecordingAudioPlayer extends AudioPlayerPlatform {
  _SpeedRecordingAudioPlayer(super.id);

  final List<double> speeds = <double>[];
  final StreamController<PlaybackEventMessage> _events =
      StreamController<PlaybackEventMessage>.broadcast();

  void _emit(int ms) {
    if (_events.isClosed) return;
    _events.add(
      PlaybackEventMessage(
        processingState: ProcessingStateMessage.ready,
        updateTime: DateTime.now(),
        updatePosition: Duration(milliseconds: ms),
        bufferedPosition: Duration(milliseconds: ms),
        duration: const Duration(seconds: 60),
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ),
    );
  }

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _emit(0);
    return LoadResponse(duration: const Duration(seconds: 60));
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();

  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    _emit(request.position?.inMilliseconds ?? 0);
    return SeekResponse();
  }

  @override
  Future<SetAndroidAudioAttributesResponse> setAndroidAudioAttributes(
    SetAndroidAudioAttributesRequest request,
  ) async => SetAndroidAudioAttributesResponse();

  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
  setAutomaticallyWaitsToMinimizeStalling(
    SetAutomaticallyWaitsToMinimizeStallingRequest request,
  ) async => SetAutomaticallyWaitsToMinimizeStallingResponse();

  @override
  Future<SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse>
  setCanUseNetworkResourcesForLiveStreamingWhilePaused(
    SetCanUseNetworkResourcesForLiveStreamingWhilePausedRequest request,
  ) async => SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async =>
      SetPitchResponse();

  @override
  Future<SetPreferredPeakBitRateResponse> setPreferredPeakBitRate(
    SetPreferredPeakBitRateRequest request,
  ) async => SetPreferredPeakBitRateResponse();

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async => SetShuffleModeResponse();

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
    SetShuffleOrderRequest request,
  ) async => SetShuffleOrderResponse();

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
    SetSkipSilenceRequest request,
  ) async => SetSkipSilenceResponse();

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async {
    speeds.add(request.speed);
    return SetSpeedResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();

  @override
  Future<SetWebCrossOriginResponse> setWebCrossOrigin(
    SetWebCrossOriginRequest request,
  ) async => SetWebCrossOriginResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    if (!_events.isClosed) await _events.close();
    return DisposeResponse();
  }
}
