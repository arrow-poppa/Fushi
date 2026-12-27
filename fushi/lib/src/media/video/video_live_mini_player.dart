/// The live stream that goes on in a small window after its page was left.
///
/// A [VideoLiveMiniPlayerSession] is everything that plays: the player, the
/// source that resolves it and the chat. The page hands it over when the viewer
/// goes back, and takes it back when the viewer opens it again. Nothing is
/// resolved or opened a second time on the way, so the stream does not stop.
///
/// Whoever holds the session owns all of it, and there is exactly one holder:
/// the page, or [VideoLiveMiniPlayerManager]. While the manager holds it no
/// chat panel is mounted, so messages and emotes are neither laid out nor
/// animated, but the chat itself stays joined.
library;

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:fushi/src/anki/source_review_navigation.dart';
import 'package:fushi/src/media/playback_route_marks.dart';
import 'package:fushi/src/media/video/remote_client_teardown.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_player_controller.dart';
import 'package:fushi/src/sync/remote_video_client.dart';
import 'package:fushi_engine/sync/fushi_library_host_service.dart'
    show RemoteVideoInfo, RemoteVideoStreamUrls;

/// Opens the page of [session] on [navigator]. The page is then its holder.
typedef VideoLiveMiniPlayerOpener =
    void Function(NavigatorState navigator, VideoLiveMiniPlayerSession session);

/// A live stream in play, on its way between its page and the mini-player.
final class VideoLiveMiniPlayerSession {
  VideoLiveMiniPlayerSession({
    required this.controller,
    required this.info,
    required this.client,
    required this.liveChat,
    required this.title,
    required this.chatVisible,
    required this.openPage,
  });

  final VideoPlayerController controller;
  final RemoteVideoInfo info;

  /// The source of the stream. It is the session's own, and closed with it.
  final RemoteVideoClient client;
  final VideoLiveChatController? liveChat;
  final String title;

  /// Whether the page had its chat open beside the picture.
  final bool chatVisible;

  /// How the page opens again. It must not hold on to the page that left.
  final VideoLiveMiniPlayerOpener openPage;

  bool _failed = false;
  bool _renewing = false;
  bool _reopenedRenewed = false;

  /// The stream ended or could not be opened again.
  bool get failed => _failed;

  /// A new address of the stream is being asked for.
  bool get renewing => _renewing;

  /// Whether whoever takes the session over has to get a new address first.
  bool get needsRenewal => _failed || _renewing;

  void _dispose() {
    controller.dispose();
    closeOwnedRemoteVideoClient(client);
  }
}

/// Holds the one live stream that plays without a page.
///
/// It is handed over with [start] and leaves with [expand] or [close]. Anything
/// else that starts to play ends it: every playing page marks its route in
/// [playbackRouteMarks], and a link from outside goes through
/// [ExternalMediaNavigation].
///
/// Listeners hear of a change in a microtask, never during a build: a page that
/// marks its route while it is built is one of the reasons to close.
class VideoLiveMiniPlayerManager extends ChangeNotifier {
  VideoLiveMiniPlayerManager._({
    PlaybackRouteMarks? marks,
    ExternalMediaNavigation? navigation,
  }) : _marks = marks ?? playbackRouteMarks,
       _navigation = navigation ?? ExternalMediaNavigation.instance;

  @visibleForTesting
  VideoLiveMiniPlayerManager.forTesting({
    PlaybackRouteMarks? marks,
    ExternalMediaNavigation? navigation,
  }) : this._(marks: marks, navigation: navigation);

  static final VideoLiveMiniPlayerManager instance =
      VideoLiveMiniPlayerManager._();

  final PlaybackRouteMarks _marks;
  final ExternalMediaNavigation _navigation;

  VideoLiveMiniPlayerSession? _session;

  /// The playing pages that were there when the session came in, which include
  /// the one it came from: it is still animating away.
  Set<Route<dynamic>> _knownRoutes = const <Route<dynamic>>{};

  /// Closed sessions whose picture may still be on screen.
  final List<VideoLiveMiniPlayerSession> _closed =
      <VideoLiveMiniPlayerSession>[];
  bool _notifyQueued = false;

  VideoLiveMiniPlayerSession? get session => _session;

  /// Whether a live stream plays without a page.
  bool get isActive => _session != null;

  /// Takes [session] over from its page, which must have taken its own
  /// listeners and callbacks off the player.
  void start(VideoLiveMiniPlayerSession session) {
    close();
    _session = session;
    session.controller
      ..onResumeLive = (() => _renewBeforeResume(session))
      ..onLiveReopenFailed = (() => _onReopenFailed(session))
      ..setOnCompleted(() => _fail(session));
    _knownRoutes = _marks.marked;
    _marks.addListener(_onPlaybackRoutesChanged);
    _navigation.registerDetached(this, close);
    _changed();
  }

  /// Opens the page of the session again. With [onlyId] it does so only if that
  /// is the stream in play. Returns whether it did.
  bool expand(NavigatorState navigator, {String? onlyId}) {
    final VideoLiveMiniPlayerSession? session = _session;
    if (session == null ||
        !navigator.mounted ||
        (onlyId != null && session.info.id != onlyId)) {
      return false;
    }
    _release(session);
    _changed();
    session.openPage(navigator, session);
    return true;
  }

  /// Ends the stream. The sound stops and the channel is left at once; the
  /// player goes when its picture is off the screen.
  void close() {
    final VideoLiveMiniPlayerSession? session = _session;
    if (session == null) return;
    _release(session);
    unawaited(session.controller.pause());
    session.liveChat?.dispose();
    _closed.add(session);
    _changed();
  }

  /// Pauses, or plays from the live edge. A stream that stopped by itself is
  /// asked for again.
  void togglePlayback() {
    final VideoLiveMiniPlayerSession? session = _session;
    if (session == null || session._renewing) return;
    if (session._failed) {
      unawaited(_renew(session));
      return;
    }
    unawaited(session.controller.playOrPause());
  }

  void _release(VideoLiveMiniPlayerSession session) {
    _session = null;
    _knownRoutes = const <Route<dynamic>>{};
    _marks.removeListener(_onPlaybackRoutesChanged);
    _navigation.unregisterDetached(this);
    session.controller
      ..onResumeLive = null
      ..onLiveReopenFailed = null
      ..setOnCompleted(null);
  }

  void _onPlaybackRoutesChanged() {
    if (_marks.marked.difference(_knownRoutes).isNotEmpty) close();
  }

  /// Before a paused stream is reopened: an address that ran out, or is about
  /// to, is replaced first. False leaves the reopening to the player.
  Future<bool> _renewBeforeResume(VideoLiveMiniPlayerSession session) async {
    session._reopenedRenewed = false;
    final Object client = session.client;
    if (client is! RemoteVideoLiveStreamMetadata ||
        !liveAddressIsExpiring(client.streamExpiresAt, now: DateTime.now())) {
      return false;
    }
    await _renew(session);
    return true;
  }

  /// The address in play did not open again. A new one gets a single chance:
  /// when that one does not open either, the stream is over.
  void _onReopenFailed(VideoLiveMiniPlayerSession session) {
    if (session._reopenedRenewed) {
      _fail(session);
    } else {
      unawaited(_renew(session));
    }
  }

  void _fail(VideoLiveMiniPlayerSession session) {
    if (!identical(_session, session) || session._failed) return;
    session._failed = true;
    _changed();
  }

  Future<void> _renew(VideoLiveMiniPlayerSession session) async {
    if (!identical(_session, session) || session._renewing) return;
    session
      .._renewing = true
      .._failed = false;
    _changed();
    bool reopened = false;
    try {
      final RemoteVideoStreamUrls urls = await session.client
          .remoteVideoStreamUrls(session.info.id);
      // Taken back meanwhile: the page sees that a renewal is due and does it.
      if (!identical(_session, session)) return;
      session._reopenedRenewed = true;
      final Object client = session.client;
      await session.controller.reopenLiveEdgeAt(
        urls.streamUrl,
        httpHeaderFields: client is RemoteVideoStreamHeaders
            ? client.httpHeaderFields
            : const <String, String>{},
      );
      reopened = true;
      session._renewing = false;
    } on Object catch (error) {
      // Only the kind of failure: an address can carry its own access token.
      debugPrint('[live-mini-player] renewal failed: ${error.runtimeType}');
    }
    if (!identical(_session, session)) return;
    session._renewing = false;
    if (!reopened) session._failed = true;
    _changed();
  }

  void _changed() {
    if (_notifyQueued) return;
    _notifyQueued = true;
    scheduleMicrotask(() {
      _notifyQueued = false;
      notifyListeners();
      if (_closed.isEmpty) return;
      final List<VideoLiveMiniPlayerSession> closed =
          List<VideoLiveMiniPlayerSession>.of(_closed);
      _closed.clear();
      // The listeners have asked for the frame that takes the picture away, and
      // this runs after it.
      WidgetsBinding.instance
        ..addPostFrameCallback((_) {
          for (final VideoLiveMiniPlayerSession session in closed) {
            session._dispose();
          }
        })
        ..ensureVisualUpdate();
    });
  }
}
