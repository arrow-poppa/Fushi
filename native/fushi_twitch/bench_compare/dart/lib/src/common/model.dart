/// Bench-local chat domain model.
///
/// It mirrors the production `fushi_twitch` models (`NormalizedChatMessage`, `ChatFragment`,
/// `ChatBatchEvent`, ...) closely enough to compare transports, without importing them: the
/// production package is a pub-workspace member and this harness lives outside the workspace.
/// Every class can render itself back to the wire JSON shape (`toCanonical`), which is what
/// `verify` compares: A and B decode JSON, B2 decodes the binary format and C converts the
/// flutter_rust_bridge DTOs, and all four must build structurally equal models.
library;

import 'dart:convert';

typedef Json = Map<String, dynamic>;

String _s(Object? v) => v is String ? v : '';
String? _so(Object? v) => v is String ? v : null;
int _i(Object? v) => v is num ? v.toInt() : 0;
int? _io(Object? v) => v is num ? v.toInt() : null;
bool _b(Object? v) => v == true;
List<Json> _rows(Object? v) => [
  for (final Object? e in (v as List<dynamic>? ?? const <dynamic>[])) e as Json,
];

// ---------------------------------------------------------------------------- fragments

sealed class Fragment {
  const Fragment();

  factory Fragment.fromJson(Json j) {
    switch (_s(j['type'])) {
      case 'text':
        return TextFragment(_s(j['text']));
      case 'emote':
        return EmoteFragment(
          id: _s(j['id']),
          name: _s(j['name']),
          url: _s(j['url']),
          animated: _b(j['animated']),
        );
      case 'gif':
        return GifFragment(
          id: _s(j['id']),
          asset: _s(j['asset']),
          width: _io(j['width']),
          height: _io(j['height']),
          previewUrl: _so(j['previewUrl']),
        );
      case 'cheermote':
        return CheermoteFragment(
          prefix: _s(j['prefix']),
          bits: _i(j['bits']),
          tier: _i(j['tier']),
          text: _s(j['text']),
        );
      case 'mention':
        return MentionFragment(
          userId: _so(j['userId']),
          login: _so(j['login']),
          name: _so(j['name']),
          text: _s(j['text']),
        );
      case 'link':
        return LinkFragment(url: _s(j['url']), text: _s(j['text']));
      default:
        return UnknownFragment(
          rawType: _s(j['rawType']),
          fallbackText: _s(j['fallbackText']),
        );
    }
  }

  /// The text this fragment contributes to the message text (a native gif has none).
  String get plainText;

  Json toCanonical();
}

final class TextFragment extends Fragment {
  const TextFragment(this.text);
  final String text;
  @override
  String get plainText => text;
  @override
  Json toCanonical() => {'type': 'text', 'text': text};
}

final class EmoteFragment extends Fragment {
  const EmoteFragment({
    required this.id,
    required this.name,
    required this.url,
    required this.animated,
  });
  final String id, name, url;
  final bool animated;
  @override
  String get plainText => name;
  @override
  Json toCanonical() => {
    'type': 'emote',
    'id': id,
    'name': name,
    'url': url,
    'animated': animated,
  };
}

final class GifFragment extends Fragment {
  const GifFragment({
    required this.id,
    required this.asset,
    this.width,
    this.height,
    this.previewUrl,
  });
  final String id, asset;
  final int? width, height;
  final String? previewUrl;
  @override
  String get plainText => '';
  @override
  Json toCanonical() => {
    'type': 'gif',
    'id': id,
    'asset': asset,
    'width': width,
    'height': height,
    'previewUrl': previewUrl,
  };
}

final class CheermoteFragment extends Fragment {
  const CheermoteFragment({
    required this.prefix,
    required this.bits,
    required this.tier,
    required this.text,
  });
  final String prefix, text;
  final int bits, tier;
  @override
  String get plainText => text;
  @override
  Json toCanonical() => {
    'type': 'cheermote',
    'prefix': prefix,
    'bits': bits,
    'tier': tier,
    'text': text,
  };
}

final class MentionFragment extends Fragment {
  const MentionFragment({
    this.userId,
    this.login,
    this.name,
    required this.text,
  });
  final String? userId, login, name;
  final String text;
  @override
  String get plainText => text;
  @override
  Json toCanonical() => {
    'type': 'mention',
    'userId': userId,
    'login': login,
    'name': name,
    'text': text,
  };
}

final class LinkFragment extends Fragment {
  const LinkFragment({required this.url, required this.text});
  final String url, text;
  @override
  String get plainText => text;
  @override
  Json toCanonical() => {'type': 'link', 'url': url, 'text': text};
}

final class UnknownFragment extends Fragment {
  const UnknownFragment({required this.rawType, required this.fallbackText});
  final String rawType, fallbackText;
  @override
  String get plainText => fallbackText;
  @override
  Json toCanonical() => {
    'type': 'unknown',
    'rawType': rawType,
    'fallbackText': fallbackText,
  };
}

// ----------------------------------------------------------------------------- messages

final class Badge {
  const Badge(this.setId, this.id, this.info);
  factory Badge.fromJson(Json j) =>
      Badge(_s(j['setId']), _s(j['id']), _s(j['info']));
  final String setId, id, info;
  Json toCanonical() => {'setId': setId, 'id': id, 'info': info};
}

final class Reply {
  const Reply({
    required this.parentMessageId,
    this.parentUserId,
    this.parentUserLogin,
    this.parentMessageBody,
    this.threadMessageId,
  });
  factory Reply.fromJson(Json j) => Reply(
    parentMessageId: _s(j['parentMessageId']),
    parentUserId: _so(j['parentUserId']),
    parentUserLogin: _so(j['parentUserLogin']),
    parentMessageBody: _so(j['parentMessageBody']),
    threadMessageId: _so(j['threadMessageId']),
  );
  final String parentMessageId;
  final String? parentUserId,
      parentUserLogin,
      parentMessageBody,
      threadMessageId;
  Json toCanonical() => {
    'parentMessageId': parentMessageId,
    'parentUserId': parentUserId,
    'parentUserLogin': parentUserLogin,
    'parentMessageBody': parentMessageBody,
    'threadMessageId': threadMessageId,
  };
}

sealed class Item {
  const Item();

  factory Item.fromJson(Json j) {
    switch (_s(j['kind'])) {
      case 'message':
        return MessageItem(Message.fromJson(j));
      case 'deletion':
        return DeletionItem(
          messageId: _s(j['messageId']),
          userId: _so(j['userId']),
          login: _so(j['login']),
        );
      case 'clear':
        return ClearItem(userId: _so(j['userId']), login: _so(j['login']));
      default:
        return NoticeItem(
          noticeType: _s(j['noticeType']),
          systemMessage: _s(j['systemMessage']),
          text: _s(j['text']),
          messageId: _so(j['messageId']),
          userId: _so(j['userId']),
          login: _so(j['login']),
          displayName: _so(j['displayName']),
        );
    }
  }

  Json toCanonical();
}

final class MessageItem extends Item {
  const MessageItem(this.message);
  final Message message;
  @override
  Json toCanonical() => message.toCanonical();
}

final class DeletionItem extends Item {
  const DeletionItem({required this.messageId, this.userId, this.login});
  final String messageId;
  final String? userId, login;
  @override
  Json toCanonical() => {
    'kind': 'deletion',
    'messageId': messageId,
    'userId': userId,
    'login': login,
  };
}

final class ClearItem extends Item {
  const ClearItem({this.userId, this.login});
  final String? userId, login;
  @override
  Json toCanonical() => {'kind': 'clear', 'userId': userId, 'login': login};
}

final class NoticeItem extends Item {
  const NoticeItem({
    required this.noticeType,
    required this.systemMessage,
    required this.text,
    this.messageId,
    this.userId,
    this.login,
    this.displayName,
  });
  final String noticeType, systemMessage, text;
  final String? messageId, userId, login, displayName;
  @override
  Json toCanonical() => {
    'kind': 'notice',
    'noticeType': noticeType,
    'systemMessage': systemMessage,
    'text': text,
    'messageId': messageId,
    'userId': userId,
    'login': login,
    'displayName': displayName,
  };
}

final class Message {
  const Message({
    required this.id,
    required this.channelId,
    required this.channelLogin,
    required this.userId,
    required this.login,
    required this.displayName,
    required this.color,
    required this.badges,
    required this.fragments,
    required this.text,
    required this.messageType,
    required this.reply,
    required this.bits,
    required this.receivedAtMs,
    required this.truncated,
  });

  factory Message.fromJson(Json j) => Message(
    id: _s(j['id']),
    channelId: _s(j['channelId']),
    channelLogin: _s(j['channelLogin']),
    userId: _s(j['userId']),
    login: _s(j['login']),
    displayName: _s(j['displayName']),
    color: _so(j['color']),
    badges: _rows(j['badges']).map(Badge.fromJson).toList(growable: false),
    fragments: _rows(
      j['fragments'],
    ).map(Fragment.fromJson).toList(growable: false),
    text: _s(j['text']),
    messageType: _s(j['messageType']),
    reply: j['reply'] is Map ? Reply.fromJson(j['reply'] as Json) : null,
    bits: _io(j['bits']),
    receivedAtMs: _i(j['receivedAtMs']),
    truncated: _b(j['truncated']),
  );

  final String id, channelId, channelLogin, userId, login, displayName;
  final String? color;
  final List<Badge> badges;
  final List<Fragment> fragments;
  final String text, messageType;
  final Reply? reply;
  final int? bits;

  /// Production: milliseconds. In the benchmark the producer stamps the benchmark clock in
  /// microseconds here, so delivery latency is `now - receivedAtMs`.
  final int receivedAtMs;
  final bool truncated;

  Json toCanonical() => {
    'kind': 'message',
    'id': id,
    'channelId': channelId,
    'channelLogin': channelLogin,
    'userId': userId,
    'login': login,
    'displayName': displayName,
    'color': color,
    'badges': [for (final b in badges) b.toCanonical()],
    'fragments': [for (final f in fragments) f.toCanonical()],
    'text': text,
    'messageType': messageType,
    'reply': reply?.toCanonical(),
    'bits': bits,
    'receivedAtMs': receivedAtMs,
    'truncated': truncated,
  };
}

// ------------------------------------------------------------------------------- events

String sessionIdOf(int generation) => 'chat-$generation';

sealed class PollEvent {
  const PollEvent();

  factory PollEvent.fromJson(Json j) {
    switch (_s(j['type'])) {
      case 'chatBatch':
        return BatchEvent(
          generation: _i(j['generation']),
          items: _rows(j['items']).map(Item.fromJson).toList(growable: false),
        );
      case 'resyncRequired':
        return ResyncEvent(
          generation: _i(j['generation']),
          epoch: _i(j['epoch']),
          reason: _s(j['reason']),
          droppedRetained: _i(j['droppedRetained']),
          replaySupported: _b(j['replaySupported']),
        );
      case 'session':
        return SessionEvent(
          generation: _i(j['generation']),
          channel: _s(j['channel']),
          state: _s(j['state']),
          code: _so(j['code']),
        );
      default:
        return HealthEvent(j);
    }
  }

  Json toCanonical();
}

final class BatchEvent extends PollEvent {
  const BatchEvent({required this.generation, required this.items});
  final int generation;
  final List<Item> items;
  @override
  Json toCanonical() => {
    'type': 'chatBatch',
    'sessionId': sessionIdOf(generation),
    'generation': generation,
    'items': [for (final i in items) i.toCanonical()],
  };
}

final class ResyncEvent extends PollEvent {
  const ResyncEvent({
    required this.generation,
    required this.epoch,
    required this.reason,
    required this.droppedRetained,
    required this.replaySupported,
  });
  final int generation, epoch, droppedRetained;
  final String reason;
  final bool replaySupported;
  @override
  Json toCanonical() => {
    'type': 'resyncRequired',
    'sessionId': sessionIdOf(generation),
    'generation': generation,
    'epoch': epoch,
    'reason': reason,
    'droppedRetained': droppedRetained,
    'replaySupported': replaySupported,
  };
}

final class SessionEvent extends PollEvent {
  const SessionEvent({
    required this.generation,
    required this.channel,
    required this.state,
    this.code,
  });
  final int generation;
  final String channel, state;

  /// Why the session is in this state: a word of a closed vocabulary, never prose.
  final String? code;
  @override
  Json toCanonical() => {
    'type': 'session',
    'sessionId': sessionIdOf(generation),
    'generation': generation,
    'channel': channel,
    'state': state,
    'code': ?code,
  };
}

final class HealthEvent extends PollEvent {
  const HealthEvent(this.payload);

  /// The complete wire object, including `"type": "health"`.
  final Json payload;
  @override
  Json toCanonical() => payload;
}

final class Metrics {
  const Metrics({
    required this.queueDepth,
    required this.maxQueueDepth,
    required this.droppedMessages,
    required this.droppedRetained,
    required this.eventsProcessed,
    required this.duplicates,
    required this.staleRejected,
    required this.batchesEmitted,
    required this.delivered,
    required this.reconnects,
    required this.keepaliveTimeouts,
    required this.malformed,
    required this.resyncEpochs,
    required this.resyncRequired,
  });

  factory Metrics.fromJson(Json j) => Metrics(
    queueDepth: _i(j['queueDepth']),
    maxQueueDepth: _i(j['maxQueueDepth']),
    droppedMessages: _i(j['droppedMessages']),
    droppedRetained: _i(j['droppedRetained']),
    eventsProcessed: _i(j['eventsProcessed']),
    duplicates: _i(j['duplicates']),
    staleRejected: _i(j['staleRejected']),
    batchesEmitted: _i(j['batchesEmitted']),
    delivered: _i(j['delivered']),
    reconnects: _i(j['reconnects']),
    keepaliveTimeouts: _i(j['keepaliveTimeouts']),
    malformed: _i(j['malformed']),
    resyncEpochs: _i(j['resyncEpochs']),
    resyncRequired: _b(j['resyncRequired']),
  );

  final int queueDepth,
      maxQueueDepth,
      droppedMessages,
      droppedRetained,
      eventsProcessed,
      duplicates,
      staleRejected,
      batchesEmitted,
      delivered,
      reconnects,
      keepaliveTimeouts,
      malformed,
      resyncEpochs;
  final bool resyncRequired;

  Json toCanonical() => {
    'queueDepth': queueDepth,
    'maxQueueDepth': maxQueueDepth,
    'droppedMessages': droppedMessages,
    'droppedRetained': droppedRetained,
    'eventsProcessed': eventsProcessed,
    'duplicates': duplicates,
    'staleRejected': staleRejected,
    'batchesEmitted': batchesEmitted,
    'delivered': delivered,
    'reconnects': reconnects,
    'keepaliveTimeouts': keepaliveTimeouts,
    'malformed': malformed,
    'resyncEpochs': resyncEpochs,
    'resyncRequired': resyncRequired,
  };
}

/// One decoded poll result.
final class Poll {
  const Poll({
    required this.events,
    required this.metrics,
    required this.nextPollMs,
    required this.active,
  });

  factory Poll.fromJson(Json j) => Poll(
    events: _rows(j['events']).map(PollEvent.fromJson).toList(growable: false),
    metrics: Metrics.fromJson(j['metrics'] as Json),
    nextPollMs: _i(j['nextPollMs']),
    active: _b(j['active']),
  );

  final List<PollEvent> events;
  final Metrics metrics;
  final int nextPollMs;
  final bool active;

  Json toCanonical() => {
    'events': [for (final e in events) e.toCanonical()],
    'metrics': metrics.toCanonical(),
    'nextPollMs': nextPollMs,
    'active': active,
  };
}

// --------------------------------------------------------------------------- comparison

/// Recursively key-sorted JSON text: equal for structurally equal values, whatever the map
/// insertion order.
String canonicalString(Object? value) => jsonEncode(_sorted(value));

Object? _sorted(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((k) => k as String).toList()..sort();
    return {for (final k in keys) k: _sorted(value[k])};
  }
  if (value is List) return [for (final e in value) _sorted(e)];
  return value;
}

/// First path at which `a` and `b` differ, or `null` when they are structurally equal.
String? firstDifference(Object? a, Object? b, [String path = r'$']) {
  if (a is Map && b is Map) {
    final keys = {...a.keys, ...b.keys}.map((k) => k as String).toList()
      ..sort();
    for (final key in keys) {
      if (!a.containsKey(key)) return '$path.$key (missing left)';
      if (!b.containsKey(key)) return '$path.$key (missing right)';
      final diff = firstDifference(a[key], b[key], '$path.$key');
      if (diff != null) return diff;
    }
    return null;
  }
  if (a is List && b is List) {
    if (a.length != b.length)
      return '$path (length ${a.length} != ${b.length})';
    for (var i = 0; i < a.length; i++) {
      final diff = firstDifference(a[i], b[i], '$path[$i]');
      if (diff != null) return diff;
    }
    return null;
  }
  return a == b ? null : '$path ($a != $b)';
}
