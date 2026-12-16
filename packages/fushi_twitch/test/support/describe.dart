/// Canonical text of decoded chat models, so that two decoders (the JSON one
/// and the binary one) or two lanes can be compared field by field. The models
/// carry no `==`, and a failing comparison of these strings shows exactly which
/// field differs.
library;

import 'dart:convert';

import 'package:fushi_twitch/fushi_twitch.dart';

/// Every field of [message]. `receivedAt` is when the core produced it: it is
/// part of the description only when [withTime] is set.
String describeMessage(
  NormalizedChatMessage message, {
  bool withTime = false,
}) => jsonEncode(_message(message, withTime));

Map<String, Object?> _message(NormalizedChatMessage m, bool withTime) => {
  'id': m.id,
  'channelId': m.channelId,
  'channelLogin': m.channelLogin,
  'userId': m.userId,
  'login': m.login,
  'displayName': m.displayName,
  'color': m.color,
  'text': m.text,
  'messageType': m.messageType,
  'truncated': m.truncated,
  'bits': m.bits,
  if (withTime) 'receivedAtMs': m.receivedAt?.millisecondsSinceEpoch,
  'badges': [
    for (final b in m.badges) [b.setId, b.id, b.info],
  ],
  'reply': m.reply == null
      ? null
      : [
          m.reply!.parentMessageId,
          m.reply!.parentUserId,
          m.reply!.parentUserLogin,
          m.reply!.parentMessageBody,
          m.reply!.threadMessageId,
        ],
  'fragments': [for (final f in m.fragments) describeFragment(f)],
};

List<Object?> describeFragment(ChatFragment fragment) => switch (fragment) {
  final TextChatFragment f => ['text', f.text],
  final EmoteChatFragment f => ['emote', f.id, f.name, f.url, f.animated],
  final GifChatFragment f => [
    'gif',
    f.id,
    f.asset,
    f.width,
    f.height,
    f.previewUrl,
  ],
  final CheermoteChatFragment f => [
    'cheermote',
    f.prefix,
    f.bits,
    f.tier,
    f.text,
  ],
  final MentionChatFragment f => ['mention', f.userId, f.login, f.name, f.text],
  final LinkChatFragment f => ['link', f.url, f.text],
  final UnknownChatFragment f => ['unknown', f.rawType, f.fallbackText],
};

Object? describeItem(ChatItem item, {bool withTime = true}) => switch (item) {
  final ChatMessageItem i => ['message', _message(i.message, withTime)],
  final ChatDeletionItem i => ['deletion', i.messageId, i.userId, i.login],
  final ChatClearItem i => ['clear', i.userId, i.login],
  final ChatNoticeItem i => [
    'notice',
    i.noticeType,
    i.systemMessage,
    i.text,
    i.messageId,
    i.login,
    i.displayName,
  ],
  final ChatUnknownItem i => ['unknown', i.kind],
};

String describeMetrics(ChatSessionMetrics m) => jsonEncode([
  m.queueDepth,
  m.maxQueueDepth,
  m.droppedMessages,
  m.droppedRetained,
  m.eventsProcessed,
  m.duplicates,
  m.staleRejected,
  m.batchesEmitted,
  m.delivered,
  m.reconnects,
  m.keepaliveTimeouts,
  m.malformed,
  m.resyncEpochs,
  m.resyncRequired,
]);

/// One decoded event of any of the four kinds a poll carries.
String describeEvent(Object event, {bool withTime = true}) =>
    jsonEncode(switch (event) {
      final ChatBatchEvent e => [
        'batch',
        e.sessionId,
        e.generation,
        [for (final item in e.items) describeItem(item, withTime: withTime)],
      ],
      final ChatResyncEvent e => [
        'resync',
        e.sessionId,
        e.generation,
        e.epoch,
        e.reason,
        e.droppedRetained,
        e.replaySupported,
      ],
      final ChatSessionEvent e => [
        'session',
        e.sessionId,
        e.generation,
        e.channel,
        e.state,
        e.detail,
      ],
      final EndpointHealthEvent e => [
        'health',
        [
          for (final s in e.endpoints)
            [
              s.id,
              s.name,
              s.priority,
              s.enabled,
              s.state,
              s.consecutiveFailures,
              s.cooldownRemaining.inMilliseconds,
              s.lastError,
              s.lastLatency?.inMilliseconds,
              s.successes,
              s.failures,
            ],
        ],
      ],
      _ => throw ArgumentError('not a poll event: ${event.runtimeType}'),
    });
