import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

final class TwitchChatEntry extends LiveChatEntry implements RichLiveChatEntry {
  TwitchChatEntry(this.original, int at)
    : super(
        id: original.id,
        offsetMs: at,
        author: original.displayName,
        text: original.text,
      );

  final NormalizedChatMessage original;
  @override
  String get prefix => original.badges.map((b) => '[${b.setId}] ').join();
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

  // Only visited rows request spans. Never let a partial fragment list or
  // a GIF with empty alt text change the transcript's UTF-16 positions.
  @override
  Iterable<({String text, bool emphasized})> get runs sync* {
    if (original.fragments.map((f) => f.plainText).join() != text) {
      yield (text: text, emphasized: false);
      return;
    }
    for (final ChatFragment f in original.fragments) {
      yield (
        text: f.plainText,
        emphasized:
            f is EmoteChatFragment ||
            f is CheermoteChatFragment ||
            f is MentionChatFragment ||
            f is LinkChatFragment,
      );
    }
  }
}

/// Keep display and backlog separate. Moderation always affects both.
/// The transport already bounds individual message/fragment sizes.
final class TwitchChatWindow {
  TwitchChatWindow({this.capacity = 300, this.maxUnits = 64000})
    : assert(capacity > 0 && maxUnits > 0);
  final int capacity, maxUnits;
  final List<TwitchChatEntry> _visible = [];
  final ListQueue<TwitchChatEntry> _pending = ListQueue();
  late final List<TwitchChatEntry> messages = UnmodifiableListView(_visible);
  int _units = 0, _pendingUnits = 0;
  bool gap = false;

  void markGap() {
    gap = true;
  }

  int get pendingCount => _pending.length;

  void _append(TwitchChatEntry entry) {
    _visible.add(entry);
    _units += entry.text.length;
    while (_visible.length > capacity || _units > maxUnits) {
      _units -= _visible.removeAt(0).text.length;
    }
  }

  void resume() {
    while (_pending.isNotEmpty) {
      _append(_pending.removeFirst());
    }
    _pendingUnits = 0;
  }

  void _remove(bool Function(TwitchChatEntry) remove) {
    _visible.removeWhere(remove);
    _pending.removeWhere(remove);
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
          final TwitchChatEntry entry = TwitchChatEntry(message, positionMs);
          if (entry.id.isEmpty || entry.text.length > maxUnits) {
            gap = changed = true;
          } else if (frozen) {
            _pending.addLast(entry);
            _pendingUnits += entry.text.length;
            while (_pending.length > capacity || _pendingUnits > maxUnits) {
              _pendingUnits -= _pending.removeFirst().text.length;
              gap = changed = true;
            }
          } else {
            _append(entry);
            changed = true;
          }
        case ChatDeletionItem(:final messageId):
          _remove((e) => e.id == messageId);
          changed = true;
        case ChatClearItem(:final userId):
          _remove((e) => userId == null || e.original.userId == userId);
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

final class ClientChatTransport implements TwitchChatTransport {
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
  Future<void> leave(ChatSession session) async {
    if (identical(client.chatSession, session)) await client.leaveChat();
  }

  @override
  bool get writable => client.auth.scopes.contains('user:write:chat');
  @override
  Future<bool> send(String broadcaster, String text) async =>
      (await client.sendChatMessage(
        broadcasterId: broadcaster,
        message: text,
      )).isSent;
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
    this.missingChatScope = false,
    this.onReSignIn,
  });
  final TwitchChatTransport transport;
  final String channel;
  final TwitchPlayerChannelInfo? channelInfo;
  final VoidCallback? onOpenChannel;
  final bool missingChatScope;
  @override
  final VoidCallback? onReSignIn;
  int? _refreshing;
  @override
  String? contextTitle;
  String? _statusMessage;
  @override
  String? get statusMessage => _statusMessage;
  bool _needsReSignIn = false;
  @override
  bool get needsReSignIn => _needsReSignIn;
  @override
  final ValueListenable<int?> position;
  final TwitchChatWindow _window = TwitchChatWindow();
  final Set<Object> _holds = Set.identity();
  final List<StreamSubscription<Object>> _subscriptions = [];
  ChatSession? _session;
  int _viewers = 0, _epoch = 0;
  bool _disposed = false;
  @override
  String get videoId => 'twitch:live:${channel.toLowerCase()}';
  @override
  int get positionMs => position.value ?? 0;
  @override
  bool get realtime => true;
  @override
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
      return await transport.send(session.broadcasterId, text);
    } on TwitchException {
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

  @override
  void attachViewer() {
    if (++_viewers == 1) unawaited(_join());
  }

  @override
  void detachViewer() {
    if (_viewers > 0 && --_viewers == 0) _stop();
  }

  @override
  void retry() {
    if (_viewers > 0 && status == LiveChatStatus.failed && !missingChatScope) {
      _stop();
      unawaited(_join());
      notifyListeners();
    }
  }

  bool _accept(String id, int generation) =>
      !_disposed &&
      _viewers > 0 &&
      id == _session?.sessionId &&
      generation == _session?.generation;

  static bool _isAuthRejection(String? detail) {
    if (detail == null || detail.isEmpty) return false;
    final String lower = detail.toLowerCase();
    return lower.contains('unauthorized') ||
        lower.contains('forbidden') ||
        lower.contains('sign in') ||
        lower.contains('revoked');
  }

  static String _describeSessionFailure(String? detail) {
    if (detail == null || detail.isEmpty) {
      return 'Could not connect to live chat.';
    }
    if (_isAuthRejection(detail)) {
      return 'Live chat access was rejected. Sign in again to grant chat access.';
    }
    final String lower = detail.toLowerCase();
    if (lower.contains('timeout')) {
      return 'Timed out connecting to live chat.';
    }
    if (lower.contains('worker_crashed')) {
      return 'Twitch background worker stopped. Tap retry to reconnect.';
    }
    return 'Could not connect to live chat.';
  }

  void _handleBatch(ChatBatchEvent batch) {
    if (!_accept(batch.sessionId, batch.generation)) return;
    bool changed = false;
    if (status == LiveChatStatus.loading || status == LiveChatStatus.idle) {
      status = LiveChatStatus.ready;
      _statusMessage = null;
      _needsReSignIn = false;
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
    if (!_accept(event.sessionId, event.generation)) return;
    _window.markGap();
    unawaited(_refreshMetadata(epoch));
    notifyListeners();
  }

  void _handleSession(ChatSessionEvent event) {
    if (!_accept(event.sessionId, event.generation)) return;
    if (event.detail == 'worker_crashed') _window.markGap();
    switch (event.state) {
      case 'connected':
        status = LiveChatStatus.ready;
        _statusMessage = null;
        _needsReSignIn = false;
      case 'reconnecting':
        status = LiveChatStatus.loading;
        _statusMessage = 'Reconnecting to live chat…';
        _needsReSignIn = false;
      case 'connecting':
        status = LiveChatStatus.loading;
        _statusMessage = 'Connecting to live chat…';
        _needsReSignIn = false;
      case 'error' || 'closed':
        status = LiveChatStatus.failed;
        if (_isAuthRejection(event.detail)) {
          _needsReSignIn = true;
          _statusMessage = _describeSessionFailure(event.detail);
        } else if (!_needsReSignIn) {
          // Keep the more specific error detail if an 'error' event preceded
          // the terminal 'closed' event.
          _statusMessage =
              event.state == 'closed' &&
                  _statusMessage != null &&
                  _statusMessage != 'Connecting to live chat…' &&
                  _statusMessage != 'Reconnecting to live chat…'
              ? _statusMessage
              : _describeSessionFailure(event.detail);
        }
      default:
        status = LiveChatStatus.loading;
        _statusMessage = 'Connecting to live chat…';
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

  Future<void> _join() async {
    final int epoch = ++_epoch;
    if (missingChatScope) {
      status = LiveChatStatus.failed;
      _needsReSignIn = true;
      _statusMessage =
          'Your Twitch sign-in does not include chat access. Sign in again to load live chat.';
      notifyListeners();
      return;
    }
    status = LiveChatStatus.loading;
    _statusMessage = 'Connecting to live chat…';
    _needsReSignIn = false;
    notifyListeners();

    // Subscribe BEFORE invoking `transport.join(channel)` so early session
    // events flushed by `TwitchClient.joinChat` before the Future completes
    // are buffered and replayed instead of dropped by the broadcast stream.
    final List<ChatBatchEvent> pendingBatches = <ChatBatchEvent>[];
    final List<ChatResyncEvent> pendingResyncs = <ChatResyncEvent>[];
    final List<ChatSessionEvent> pendingSessions = <ChatSessionEvent>[];
    bool joined = false;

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
      if (_disposed || epoch != _epoch) {
        if (_viewers == 0) {
          unawaited(_leave(session));
        }
        return;
      }
      _session = session;
      joined = true;
      for (final ChatSessionEvent event in pendingSessions) {
        _handleSession(event);
      }
      for (final ChatResyncEvent event in pendingResyncs) {
        _handleResync(event, epoch);
      }
      for (final ChatBatchEvent batch in pendingBatches) {
        _handleBatch(batch);
      }
      if (transport is ClientChatTransport) {
        final ChatSessionEvent? latest =
            (transport as ClientChatTransport).client.lastChatSessionEvent;
        if (latest != null && pendingSessions.isEmpty) {
          _handleSession(latest);
        }
      }
    } on TwitchException catch (error) {
      if (_disposed || epoch != _epoch) return;
      for (final StreamSubscription<Object> sub in _subscriptions) {
        unawaited(sub.cancel());
      }
      _subscriptions.clear();
      status = LiveChatStatus.failed;
      _needsReSignIn =
          error.code == 'unauthorized' || error.code == 'forbidden';
      _statusMessage = _needsReSignIn
          ? 'Live chat access was rejected. Sign in again to grant chat access.'
          : 'Could not connect to live chat.';
    }
    notifyListeners();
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
    super.dispose();
  }
}
