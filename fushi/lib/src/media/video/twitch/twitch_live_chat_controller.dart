import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:fushi/src/media/video/twitch/twitch_chat_emotes.dart';
import 'package:fushi/src/media/video/twitch/twitch_chat_trace.dart';
import 'package:fushi/src/media/video/twitch/twitch_emote_picker.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/utils/misc/error_log_service.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

final class TwitchChatEntry extends LiveChatEntry implements RichLiveChatEntry {
  TwitchChatEntry(
    this.original,
    int at, {
    this.followsGap = false,
    TwitchChatEmotes? emotes,
  }) : _emotes = emotes ?? TwitchChatEmotes(),
       super(
         id: original.id,
         offsetMs: at,
         author: original.displayName,
         text: original.text,
       );

  final NormalizedChatMessage original;

  /// The third-party emotes of the chat this is in. It also keeps the [runs].
  final TwitchChatEmotes _emotes;
  @override
  DateTime? get receivedAt => original.receivedAt;
  @override
  final bool followsGap;

  /// This message, marked as the first one after messages were lost. Entries
  /// are immutable, so a mark that moves replaces the entry that takes it.
  TwitchChatEntry afterGap() => followsGap
      ? this
      : TwitchChatEntry(original, offsetMs, followsGap: true, emotes: _emotes);
  @override
  String get reply => original.reply?.parentUserLogin == null
      ? ''
      : '↪ @${original.reply!.parentUserLogin}';
  @override
  int? get authorArgb {
    final String color = original.color ?? '';
    if (color.length != 7 || !color.startsWith('#')) return null;
    return int.tryParse('ff${color.substring(1)}', radix: 16);
  }

  // Only visited rows request spans, and they do so on every rebuild: the runs
  // are kept until the chat has other emotes. Never let a partial fragment list
  // or a GIF with empty alt text change the transcript's UTF-16 positions.
  @override
  List<LiveChatRun> get runs => _emotes.runsFor(this, () {
    final bool complete =
        original.fragments.map((f) => f.plainText).join() == text;
    return complete
        ? twitchChatRuns(original.fragments, _emotes.byName)
        : <LiveChatRun>[LiveChatRun(text)];
  });
}

/// Keep display and backlog separate. Moderation always affects both.
/// The transport already bounds individual message/fragment sizes.
final class TwitchChatWindow {
  TwitchChatWindow({this.capacity = 300, this.maxUnits = 64000})
    : assert(capacity > 0 && maxUnits > 0);
  final int capacity, maxUnits;

  /// What the messages of this window draw their third-party emotes from.
  final TwitchChatEmotes emotes = TwitchChatEmotes();
  final List<TwitchChatEntry> _visible = [];
  final List<TwitchChatEntry> _pending = [];
  late final List<TwitchChatEntry> messages = UnmodifiableListView(_visible);
  int _units = 0, _pendingUnits = 0;

  /// Whether anything was lost since the chat started. Where it was lost is on
  /// the message that follows it, [TwitchChatEntry.followsGap].
  bool gap = false;
  bool _gapBeforeNext = false;

  void markGap() {
    gap = true;
    _gapBeforeNext = true;
  }

  int get pendingCount => _pending.length;

  bool _has(String id) =>
      _visible.any((TwitchChatEntry e) => e.id == id) ||
      _pending.any((TwitchChatEntry e) => e.id == id);

  void _append(TwitchChatEntry entry) {
    _visible.add(entry);
    _units += entry.text.length;
    while (_visible.length > capacity || _units > maxUnits) {
      _units -= _visible.removeAt(0).text.length;
    }
  }

  void resume() {
    for (final TwitchChatEntry entry in _pending) {
      _append(entry);
    }
    _pending.clear();
    _pendingUnits = 0;
  }

  void _remove(bool Function(TwitchChatEntry) remove) {
    // A removed message may be the one that marks where messages were lost: the
    // mark moves to the message that takes its place, on screen or waiting.
    bool lost = false;
    for (final List<TwitchChatEntry> entries in [_visible, _pending]) {
      int kept = 0;
      for (int i = 0; i < entries.length; i++) {
        final TwitchChatEntry entry = entries[i];
        if (remove(entry)) {
          lost = lost || entry.followsGap;
        } else {
          entries[kept++] = lost ? entry.afterGap() : entry;
          lost = false;
        }
      }
      entries.length = kept;
    }
    if (lost) _gapBeforeNext = true;
    _units = _visible.fold(0, (int sum, e) => sum + e.text.length);
    _pendingUnits = _pending.fold(0, (int sum, e) => sum + e.text.length);
  }

  bool apply(
    Iterable<ChatItem> items, {
    required bool frozen,
    required int positionMs,
  }) {
    bool changed = false;
    for (final ChatItem item in items) {
      switch (item) {
        case ChatMessageItem(:final message):
          // The panel tells messages apart by their id. The core drops a repeated
          // delivery, but not one message that arrives as two deliveries.
          if (_has(message.id)) continue;
          final TwitchChatEntry entry = TwitchChatEntry(
            message,
            positionMs,
            followsGap: _gapBeforeNext,
            emotes: emotes,
          );
          if (entry.id.isEmpty || entry.text.length > maxUnits) {
            markGap();
            changed = true;
          } else if (frozen) {
            _gapBeforeNext = false;
            _pending.add(entry);
            _pendingUnits += entry.text.length;
            while (_pending.length > capacity || _pendingUnits > maxUnits) {
              _pendingUnits -= _pending.removeAt(0).text.length;
              gap = changed = true;
              if (_pending.isEmpty) {
                _gapBeforeNext = true;
              } else {
                _pending.first = _pending.first.afterGap();
              }
            }
          } else {
            _gapBeforeNext = false;
            _append(entry);
            changed = true;
          }
        case ChatDeletionItem(:final messageId):
          _remove((e) => e.id == messageId);
          changed = true;
        case ChatClearItem(:final userId):
          _remove((e) => userId == null || e.original.userId == userId);
          // A cleared chat has nothing before the next message to be missing.
          if (userId == null) _gapBeforeNext = false;
          changed = true;
        case ChatNoticeItem() || ChatUnknownItem():
          break;
      }
    }
    return changed;
  }
}

/// Keep EventSub and Helix in the existing client. A narrow interface lets
/// tests drive real lifecycle and moderation callbacks without an FFI worker.
abstract interface class TwitchChatTransport {
  Stream<ChatBatchEvent> get batches;
  Stream<ChatSessionEvent> get sessions;
  Stream<ChatResyncEvent> get resyncs;
  Future<ChatSession> join(String channel);
  Future<void> leave(ChatSession session);
  bool get writable;
  Future<bool> send(String broadcaster, String text);
  Future<String> refresh(String channel);
}

/// A transport that also knows the third-party emotes of a channel. Apart from
/// [TwitchChatTransport], because a chat is complete without them.
abstract interface class TwitchChatEmoteSource {
  Future<ChannelEmotes> channelEmotes(String broadcaster);
}

final class ClientChatTransport
    implements
        TwitchChatTransport,
        TwitchChatEmoteSource,
        TwitchEmoteCatalogSource {
  const ClientChatTransport(this.client, {required this.ensureSession});
  final Future<void> Function() ensureSession;
  final TwitchClient client;
  @override
  Stream<ChatBatchEvent> get batches => client.chatBatches;
  @override
  Stream<ChatSessionEvent> get sessions => client.chatSessions;
  @override
  Stream<ChatResyncEvent> get resyncs => client.chatResyncs;
  @override
  Future<ChatSession> join(String channel) async {
    await ensureSession();
    return client.joinChat(channel);
  }

  @override
  Future<void> leave(ChatSession session) => client.leaveChat(only: session);

  @override
  bool get writable => client.auth.scopes.contains('user:write:chat');
  @override
  Future<bool> send(String broadcaster, String text) async =>
      (await client.sendChatMessage(
        broadcasterId: broadcaster,
        message: text,
      )).isSent;
  @override
  Future<ChannelEmotes> channelEmotes(String broadcaster) =>
      client.channelEmotes(broadcaster);
  @override
  Future<TwitchEmoteCatalog> twitchChatEmotes(String broadcaster) =>
      client.twitchChatEmotes(broadcaster);
  @override
  bool get readsUserEmotes => client.auth.scopes.contains('user:read:emotes');
  @override
  Future<String> refresh(String channel) async {
    final TwitchChannelProfile profile = await client.channelProfile(
      login: channel,
    );
    return profile.stream?.title ?? profile.channel.title;
  }
}

/// Compact channel metadata attached to Twitch chat/player surfaces.
final class TwitchPlayerChannelInfo {
  const TwitchPlayerChannelInfo({
    required this.login,
    required this.displayName,
    this.title = '',
    this.category = '',
    this.viewerCount,
    this.avatarUrl = '',
    this.isPartner = false,
  });

  final String login;
  final String displayName;
  final String title;
  final String category;
  final int? viewerCount;
  final String avatarUrl;
  final bool isPartner;
}

final class TwitchLiveChatController extends VideoLiveChatController {
  TwitchLiveChatController({
    required this.transport,
    required this.channel,
    required this.position,
    this.channelInfo,
    this.onOpenChannel,
    this.blockedBy,
    this.onReSignIn,
    TwitchChatTrace? trace,
  }) : trace = trace ?? TwitchChatTrace(TwitchChatPlayer.native);

  /// What happened to this chat, for the diagnostics.
  final TwitchChatTrace trace;
  final TwitchChatTransport transport;
  final String channel;
  final TwitchPlayerChannelInfo? channelInfo;
  final VoidCallback? onOpenChannel;

  /// Why this chat cannot be joined now (nobody is signed in, or the sign-in
  /// lacks chat), or null when it can. Asked before every join, so signing in
  /// from the chat is enough to start it.
  final LiveChatNotice? Function()? blockedBy;
  @override
  final VoidCallback? onReSignIn;
  late final TwitchEmotePicker? _emotePicker = switch (transport) {
    final TwitchEmoteCatalogSource source => TwitchEmotePicker(
      source,
      onReSignIn: onReSignIn,
    ),
    _ => null,
  };
  @override
  LiveChatEmotePickerSource? get emotePicker => _emotePicker;
  int? _refreshing;
  int? _loadingEmotes;
  @override
  String? contextTitle;
  LiveChatNotice? _notice;
  @override
  LiveChatNotice? get notice => _notice;
  @override
  final ValueListenable<int?> position;
  final TwitchChatWindow _window = TwitchChatWindow();
  final Set<Object> _holds = Set.identity();
  final List<StreamSubscription<Object>> _subscriptions = [];
  ChatSession? _session;
  int _viewers = 0, _epoch = 0;
  bool _joining = false;
  bool _disposed = false;
  @override
  String get videoId => 'twitch:live:${channel.toLowerCase()}';
  @override
  int get positionMs => position.value ?? 0;
  @override
  bool get realtime => true;
  @override
  int? get viewerCount => channelInfo?.viewerCount;

  /// Whether anything was lost since the chat started.
  bool get gap => _window.gap;
  @override
  bool get probeFailed => false;
  @override
  List<LiveChatEntry> get messages => _window.messages;
  @override
  LiveChatStatus status = LiveChatStatus.idle;
  @override
  bool get canSend =>
      status == LiveChatStatus.ready && _session != null && transport.writable;

  @override
  Future<bool> send(String text) async {
    final ChatSession? session = _session;
    if (!canSend || session == null || text.trim().isEmpty) return false;
    try {
      final bool sent = await transport.send(session.broadcasterId, text);
      if (!sent) trace.sendFailures++;
      return sent;
    } on TwitchException {
      trace.sendFailures++;
      return false;
    }
  }

  @override
  void freeze(Object owner, bool frozen) {
    if (frozen) {
      _holds.add(owner);
    } else if (_holds.remove(owner) &&
        _holds.isEmpty &&
        _window.pendingCount > 0) {
      _window.resume();
      if (!_disposed) {
        scheduleMicrotask(() {
          if (!_disposed) notifyListeners();
        });
      }
    }
  }

  /// The channel is joined by the first viewer and stays joined until
  /// [dispose], so a tab switch or a rotation, which unmounts one chat panel and
  /// mounts another, neither leaves it nor loses messages. A connection that
  /// failed is joined again by the next viewer.
  @override
  void attachViewer() {
    trace.viewerAttached = true;
    if (++_viewers > 1 || _joining) return;
    if (_session != null && status != LiveChatStatus.failed) return;
    _stop();
    unawaited(_join());
  }

  @override
  void detachViewer() {
    if (_viewers > 0) _viewers--;
  }

  @override
  void retry() {
    _emotePicker?.signInMayHaveChanged();
    if (_viewers > 0 && status == LiveChatStatus.failed) {
      _stop();
      unawaited(_join());
      notifyListeners();
    }
  }

  bool _accept(String id, int generation) =>
      !_disposed &&
      id == _session?.sessionId &&
      generation == _session?.generation;

  /// The notice for a connection that failed, from the one vocabulary of codes the native core
  /// speaks: a [ChatSessionEvent.code] when a session ended, a [TwitchException.code] when it
  /// could not even be joined. Codes are compared exactly, never searched; one this does not
  /// know is a plain failure.
  ///
  /// `not_configured` is grouped with the refusals because the way out is the same place: the
  /// Twitch settings, which `onReSignIn` opens and which show a missing client id.
  static LiveChatNotice _failureNotice(String? code) => switch (code) {
    'unauthorized' ||
    'forbidden' ||
    'not_configured' => LiveChatNotice.accessRejected,
    'timeout' ||
    'connect_timeout' ||
    'welcome_timeout' ||
    'subscribe_timeout' ||
    'handoff_timeout' ||
    'keepalive_timeout' ||
    'network_timeout' => LiveChatNotice.timedOut,
    'worker_crashed' => LiveChatNotice.connectionStopped,
    _ => LiveChatNotice.failed,
  };

  void _handleBatch(ChatBatchEvent batch) {
    final int received = batch.items.whereType<ChatMessageItem>().length;
    if (!_accept(batch.sessionId, batch.generation)) {
      trace.otherSessionMessages += received;
      return;
    }
    trace.messages += received;
    bool changed = false;
    if (status == LiveChatStatus.loading || status == LiveChatStatus.idle) {
      status = LiveChatStatus.ready;
      _notice = null;
      changed = true;
    }
    if (_window.apply(
      batch.items,
      frozen: _holds.isNotEmpty,
      positionMs: positionMs,
    )) {
      changed = true;
    }
    if (changed) notifyListeners();
  }

  void _handleResync(ChatResyncEvent event, int epoch) {
    if (!_accept(event.sessionId, event.generation)) {
      trace.otherSessionEvents++;
      return;
    }
    trace.resyncs++;
    _window.markGap();
    unawaited(_refreshMetadata(epoch));
    // The connection is back. The core answers from what it keeps unless that is
    // old or could not be read.
    unawaited(_loadEmotes(_session?.broadcasterId ?? '', epoch));
    notifyListeners();
  }

  /// An `error` and the `closed` that follows it carry the same code, so either one says the
  /// same thing and the later one needs no memory of the earlier.
  void _handleSession(ChatSessionEvent event) {
    if (!_accept(event.sessionId, event.generation)) {
      trace.otherSessionEvents++;
      return;
    }
    trace.sessionChanged(event.state, event.code);
    if (event.code == 'worker_crashed') _window.markGap();
    switch (event.state) {
      case 'connected':
        status = LiveChatStatus.ready;
        _notice = null;
      case 'reconnecting':
        status = LiveChatStatus.loading;
        _notice = LiveChatNotice.reconnecting;
      case 'error' || 'closed':
        status = LiveChatStatus.failed;
        _notice = _failureNotice(event.code);
      default:
        // `connecting`, and a state a newer core may add: still waiting for the connection.
        status = LiveChatStatus.loading;
        _notice = LiveChatNotice.connecting;
    }
    notifyListeners();
  }

  Future<void> _refreshMetadata(int epoch) async {
    if (_refreshing == epoch) return;
    _refreshing = epoch;
    try {
      final String title = await transport.refresh(channel);
      if (_disposed || epoch != _epoch) return;
      contextTitle = title;
      notifyListeners();
    } on TwitchException {
      // A metadata failure must not interrupt an otherwise healthy socket.
    } finally {
      if (_refreshing == epoch) _refreshing = null;
    }
  }

  /// Fetches the third-party emotes of the joined channel, one request at a time.
  /// Nothing waits for it and nothing depends on it: without an answer the names
  /// stay as they are.
  Future<void> _loadEmotes(String broadcaster, int epoch) async {
    final Object source = transport;
    if (source is! TwitchChatEmoteSource || broadcaster.isEmpty) return;
    if (_loadingEmotes == epoch) return;
    _loadingEmotes = epoch;
    try {
      final ChannelEmotes emotes = await source.channelEmotes(broadcaster);
      // Empty is also what an outage looks like: keep the ones there are.
      if (_disposed || epoch != _epoch || emotes.byName.isEmpty) return;
      _window.emotes.byName = emotes.byName;
      _emotePicker?.showThirdParty(emotes);
      notifyListeners();
    } on TwitchException {
      // Nothing is missing from the chat without them.
    } finally {
      if (_loadingEmotes == epoch) _loadingEmotes = null;
    }
  }

  Future<void> _join() async {
    final int epoch = ++_epoch;
    _joining = false;
    final LiveChatNotice? blocked = blockedBy?.call();
    if (blocked != null) {
      if (blocked == LiveChatNotice.signedOut) {
        trace.signedOut();
      } else {
        trace.scopeMissing();
      }
      status = LiveChatStatus.failed;
      _notice = blocked;
      notifyListeners();
      return;
    }
    trace.joinStarted();
    _joining = true;
    status = LiveChatStatus.loading;
    _notice = LiveChatNotice.connecting;
    notifyListeners();

    // Subscribe BEFORE invoking `transport.join(channel)` so early session
    // events flushed by `TwitchClient.joinChat` before the Future completes
    // are buffered and replayed instead of dropped by the broadcast stream.
    // This is the only way events reach the controller: the client keeps no
    // "latest event" to ask for afterwards, because `joinChat` starts a new
    // session and everything the session says comes through these streams.
    final List<ChatBatchEvent> pendingBatches = <ChatBatchEvent>[];
    final List<ChatResyncEvent> pendingResyncs = <ChatResyncEvent>[];
    final List<ChatSessionEvent> pendingSessions = <ChatSessionEvent>[];
    bool joined = false;
    // Whether this join is still the one the chat waits for.
    bool current() => !_disposed && epoch == _epoch;

    _subscriptions.add(
      transport.batches.listen((ChatBatchEvent batch) {
        if (!joined) {
          pendingBatches.add(batch);
        } else {
          _handleBatch(batch);
        }
      }),
    );
    _subscriptions.add(
      transport.resyncs.listen((ChatResyncEvent event) {
        if (!joined) {
          pendingResyncs.add(event);
        } else {
          _handleResync(event, epoch);
        }
      }),
    );
    _subscriptions.add(
      transport.sessions.listen((ChatSessionEvent event) {
        if (!joined) {
          pendingSessions.add(event);
        } else {
          _handleSession(event);
        }
      }),
    );

    try {
      final ChatSession session = await transport.join(channel);
      trace.joined(current: current());
      if (!current()) {
        // A newer join replaces this session in the client; a disposed chat
        // has to leave it itself.
        if (_disposed) unawaited(_leave(session));
        return;
      }
      _session = session;
      joined = true;
      _emotePicker?.joined(session.broadcasterId);
      unawaited(_loadEmotes(session.broadcasterId, epoch));
      for (final ChatSessionEvent event in pendingSessions) {
        _handleSession(event);
      }
      for (final ChatResyncEvent event in pendingResyncs) {
        _handleResync(event, epoch);
      }
      for (final ChatBatchEvent batch in pendingBatches) {
        _handleBatch(batch);
      }
    } on TwitchException catch (error) {
      trace.joinFailed(error.code, current: current());
      if (!current()) return;
      _failJoin(_failureNotice(error.code));
    } on Object catch (error, stack) {
      // Anything else must not leave the panel on "connecting" for good, where
      // retry is not offered. Only the type is logged: the message of an error
      // from the stored settings could quote them.
      ErrorLogService.instance.log(
        'TwitchLiveChat.join',
        'join failed: ${error.runtimeType}',
        stack,
      );
      trace.joinFailed('internal', current: current());
      if (!current()) return;
      _failJoin(LiveChatNotice.failed);
    } finally {
      // Whatever the join ended with, the next viewer may join again.
      if (epoch == _epoch) _joining = false;
    }
    notifyListeners();
  }

  void _failJoin(LiveChatNotice notice) {
    for (final StreamSubscription<Object> sub in _subscriptions) {
      unawaited(sub.cancel());
    }
    _subscriptions.clear();
    status = LiveChatStatus.failed;
    _notice = notice;
  }

  Future<void> _leave(ChatSession session) async {
    try {
      await transport.leave(session);
    } on TwitchException {
      // The hub may already have closed this worker during logout.
    }
  }

  void _stop() {
    _epoch++;
    for (final sub in _subscriptions) {
      unawaited(sub.cancel());
    }
    _subscriptions.clear();
    final ChatSession? session = _session;
    if (session != null) unawaited(_leave(session));
    _session = null;
    if (messages.isNotEmpty) _window.markGap();
  }

  @override
  void dispose() {
    _disposed = true;
    _viewers = 0;
    _stop();
    _emotePicker?.dispose();
    super.dispose();
  }
}
