part of '../video_fushi_page.dart';

/// Opens the page of a live stream that comes back from the mini-player. It
/// holds on to [repo] alone, never to the page the stream was handed over by.
VideoLiveMiniPlayerOpener _liveSessionPageOpener(VideoBookRepository repo) =>
    (NavigatorState navigator, VideoLiveMiniPlayerSession session) {
      // A channel that is still being asked for would open over this page.
      twitchLaunchGate.supersede();
      unawaited(
        navigator.push(
          adaptivePageRoute<void>(
            context: navigator.context,
            builder: (BuildContext context) => VideoFushiPage.neutralizedRemote(
              info: session.info,
              client: session.client,
              repo: repo,
              ownsRemoteClient: true,
              adoptedLive: session,
            ),
          ),
        ),
      );
    };

/// A live stream on its way to the mini-player and back
/// ([VideoLiveMiniPlayerManager]): the player, the source and the chat change
/// hands as they are, and nothing is resolved or opened again.
extension _VideoLiveHandoff on _VideoFushiPageState {
  /// Whether the stream can go on without this page: it is live, in play, and
  /// nothing about it is still being loaded, reloaded or taken over.
  bool _canGoOnInMiniPlayer(VideoPlayerController controller) =>
      isMobilePlatform &&
      !_webMode &&
      !_inMiniWindow &&
      _mediaCapabilities?.isLive == true &&
      widget.ownsRemoteClient &&
      !_isRemoteCollection &&
      !_sourceReviewActive &&
      !_failed &&
      !_missingResource &&
      _videoReadyToShow &&
      _adoptedLive == null &&
      _remoteSwitchPhase.value == null &&
      controller.mediaOpened &&
      !controller.isAtNaturalEnd &&
      ModalRoute.of(context)?.isCurrent == true;

  /// Leaves the page and lets its live stream go on in the small window.
  /// Returns false, with nothing done, when there is no stream that could.
  bool _minimizeToMiniPlayer() {
    final VideoPlayerController? controller = _controller;
    final RemoteVideoInfo? info = widget.remoteInfo;
    final RemoteVideoClient? client = widget.remoteClient;
    if (controller == null ||
        info == null ||
        client == null ||
        !_canGoOnInMiniPlayer(controller)) {
      return false;
    }
    final NavigatorState navigator = Navigator.of(context);
    _letGoOfPlayer(controller);
    _handedOffToMiniPlayer = true;
    VideoLiveMiniPlayerManager.instance.start(
      VideoLiveMiniPlayerSession(
        controller: controller,
        info: info,
        client: client,
        liveChat: _liveChat,
        title: _title ?? info.title,
        chatVisible: _liveChatVisible.value,
        openPage: _liveSessionPageOpener(widget.repo),
      ),
    );
    navigator.pop();
    return true;
  }

  /// Takes everything this page has put on [controller] off it again, so that
  /// the player calls nobody who is gone. Whatever [_applyLoad] and the other
  /// parts add to the player has its counterpart here; the test
  /// `video_live_handoff_wiring_test.dart` compares the two.
  void _letGoOfPlayer(VideoPlayerController controller) {
    // Loads and address renewals on their way find another one in charge.
    ++_episodeLoadSeq;
    ++_remotePlaybackGeneration;
    _networkOpenDiagnoseTimer?.cancel();
    _networkOpenDiagnoseTimer = null;
    _firstFramePromoteTimer?.cancel();
    _firstFramePromoteTimer = null;
    _stopAdaptiveQuality();
    controller
      ..removeListener(_promoteVideoReadyOnFirstFrame)
      ..removeListener(_syncWindowAspectRatioLock)
      ..removeListener(_syncRemotePlaybackPausedState)
      ..removeListener(_onDiscNavigationChanged)
      ..removeListener(_onRemoteDiscBufferingChanged)
      ..removeListener(_onCaretControllerTick)
      ..setOnCompleted(null)
      ..onSuspectedBlackFlicker = null
      ..onPlaybackError = null
      ..onExternalAudioTrackFailed = null
      ..onResumeLive = null
      ..onLiveReopenFailed = null
      ..onCuesReplaced = null
      ..onEmbeddedSubtitleAutoLoadPending = null
      ..onPositionWrite = null
      ..onExternalSeekNotified = null;
    controller.dolbyVisionColorsUnsupportedNotifier.removeListener(
      _onDolbyVisionColorsUnsupportedChanged,
    );
    _detachControllerChapterListener();
    _detachLiveVideoStats();
    _unregisterVideoRemote();
    _detachControllerLookup();
    ExternalMediaNavigation.instance.unregister(this);
    // A message held in place for a lookup would hold back the whole chat.
    _liveChat?.freeze(_liveChatHitTester, false);
  }

  /// Shows the stream this page was opened with from the first frame on. Runs
  /// in [State.initState], before anything is loaded.
  void _takeLiveSession() {
    final VideoLiveMiniPlayerSession? session = widget.adoptedLive;
    if (session == null) return;
    _adoptedLive = session;
    _controller = session.controller;
    _videoReadyToShow = true;
    _title = session.title;
    _titleNotifier.value = session.title;
    final VideoLiveChatController? chat = session.liveChat;
    if (chat == null) return;
    _liveChat = chat;
    _liveChatController = session.controller;
    _portraitTab.value = VideoPortraitTab.chat;
    _liveChatVisible.value = session.chatVisible;
  }

  /// Puts this page's listeners and state on the stream it took over, the way a
  /// load does once its stream is open.
  Future<void> _adoptLiveSession(VideoLiveMiniPlayerSession session) async {
    ++_episodeLoadSeq;
    ++_remotePlaybackGeneration;
    _remoteLastAttemptedEpisode = 0;
    _currentEpisode = 0;
    try {
      await _applyLoad(
        videoPath: null,
        mediaUri: session.controller.mediaUri,
        cues: const <AudioCue>[],
        title: session.title,
        initialPositionMs: 0,
        startIntent: EpisodeStartIntent.initialOpen,
        detectHls: false,
        alreadyPlaying: true,
      );
    } finally {
      _adoptedLive = null;
    }
    if (!mounted) return;
    _showStreamNotice(session.client);
    // The stream stopped, or was being asked for again, without this page.
    if (session.needsRenewal) await _renewLiveAddress();
  }
}
