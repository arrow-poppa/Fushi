part of '../fushi_twitch.dart';

typedef _Json = Map<String, dynamic>;

_Json _asJson(Object? value) =>
    value is Map ? value.cast<String, dynamic>() : <String, dynamic>{};
Iterable<_Json> _rows(Object? value) =>
    (value as List? ?? const []).whereType<Map>().map(_asJson);
List<T> _list<T>(Object? value, T Function(_Json) parse) =>
    List<T>.unmodifiable(_rows(value).map(parse));
String _s(Object? value, [String fallback = '']) =>
    value is String ? value : (value == null ? fallback : value.toString());
String? _so(Object? value) =>
    value is String && value.isNotEmpty ? value : null;
int _i(Object? value, [int fallback = 0]) =>
    value is num ? value.toInt() : fallback;
int? _io(Object? value) => value is num ? value.toInt() : null;
double? _do(Object? value) => value is num ? value.toDouble() : null;
bool _b(Object? value) => value == true;
List<String> _strings(Object? value) =>
    List.unmodifiable((value as List? ?? const []).whereType<String>());
DateTime? _date(Object? value) =>
    value is String ? DateTime.tryParse(value) : null;
DateTime? _epoch(Object? value) => value is num && value > 0
    ? DateTime.fromMillisecondsSinceEpoch(value.toInt(), isUtc: true)
    : null;

/// A stable error code from the native core (for example `unauthorized`,
/// `rate_limited`, `invalid_channel`, `authorization_required`) or from this
/// package (`native`, `closed`, `busy`, `cancelled`, `storage`). Messages are
/// sanitized by the core and never contain tokens, urls with queries or
/// response bodies.
final class TwitchException implements Exception {
  const TwitchException(
    this.code, {
    this.message,
    this.status,
    this.retryAfter,
  });

  factory TwitchException.fromEnvelope(_Json envelope) => TwitchException(
    _s(envelope['error'], 'bridge'),
    message: _so(envelope['message']),
    status: _io(envelope['status']),
    retryAfter: envelope['retryAfterMs'] is num
        ? Duration(milliseconds: _i(envelope['retryAfterMs']))
        : null,
  );

  final String code;
  final String? message;
  final int? status;
  final Duration? retryAfter;

  @override
  String toString() =>
      'TwitchException($code${status == null ? '' : ', $status'})';
}

/// Single secure record for the opaque credential blob the native core hands
/// back. `write(null)` must delete it. Tokens never reach any other storage.
abstract interface class TwitchVault {
  Future<String?> read();
  Future<void> write(String? value);
}

final class TwitchEvent {
  const TwitchEvent(this.operation, {required this.loading, this.error});
  final String operation;
  final bool loading;
  final String? error;
}

// ---------------------------------------------------------------------- auth

final class TwitchAuthState {
  const TwitchAuthState({
    this.authenticated = false,
    this.userId = '',
    this.login = '',
    this.scopes = const [],
    this.expiresAt,
    this.validated,
  });

  factory TwitchAuthState.fromJson(Map<String, dynamic> data) =>
      TwitchAuthState(
        authenticated: _b(data['authenticated']),
        userId: _s(data['userId']),
        login: _s(data['login']),
        scopes: _strings(data['scopes']),
        expiresAt: _epoch(data['expiresAtMs']),
        validated: data['validated'] is bool ? data['validated'] as bool : null,
      );

  final bool authenticated;
  final String userId, login;
  final List<String> scopes;
  final DateTime? expiresAt;
  final bool? validated;
}

/// Whose twitch.tv web session direct playback uses. The token itself stays in
/// its vault entry and in the native core.
final class TwitchWebSession {
  const TwitchWebSession({required this.userId, required this.login});

  factory TwitchWebSession.fromJson(Map<String, dynamic> data) =>
      TwitchWebSession(userId: _s(data['userId']), login: _s(data['login']));

  final String userId;
  final String login;
}

final class DeviceAuthChallenge {
  const DeviceAuthChallenge({
    required this.userCode,
    required this.verificationUri,
    required this.expiresAt,
    required this.interval,
  });

  factory DeviceAuthChallenge.fromJson(Map<String, dynamic> data) =>
      DeviceAuthChallenge(
        userCode: _s(data['userCode']),
        verificationUri: _s(data['verificationUri']),
        expiresAt:
            _epoch(data['expiresAtMs']) ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        interval: Duration(milliseconds: _i(data['intervalMs'], 5000)),
      );

  final String userCode, verificationUri;
  final DateTime expiresAt;
  final Duration interval;
}

enum DeviceAuthStatus { pending, slowDown, authorized, denied, expired }

final class DeviceAuthPoll {
  const DeviceAuthPoll({required this.status, this.interval, this.auth});

  factory DeviceAuthPoll.fromJson(Map<String, dynamic> data) {
    final status = switch (_s(data['status'])) {
      'authorized' => DeviceAuthStatus.authorized,
      'slow_down' => DeviceAuthStatus.slowDown,
      'denied' => DeviceAuthStatus.denied,
      'expired' => DeviceAuthStatus.expired,
      _ => DeviceAuthStatus.pending,
    };
    return DeviceAuthPoll(
      status: status,
      interval: data['intervalMs'] is num
          ? Duration(milliseconds: _i(data['intervalMs']))
          : null,
      auth: data['auth'] is Map
          ? TwitchAuthState.fromJson(_asJson(data['auth']))
          : null,
    );
  }

  final DeviceAuthStatus status;
  final Duration? interval;
  final TwitchAuthState? auth;
}

final class PkceChallenge {
  const PkceChallenge({required this.authorizeUrl, required this.state});
  factory PkceChallenge.fromJson(Map<String, dynamic> data) => PkceChallenge(
    authorizeUrl: _s(data['authorizeUrl']),
    state: _s(data['state']),
  );
  final String authorizeUrl, state;
}

// --------------------------------------------------------------------- helix

final class TwitchPage<T> {
  const TwitchPage(this.items, this.cursor);
  final List<T> items;
  final String? cursor;
}

final class TwitchUser {
  TwitchUser.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      login = _s(data['login']),
      displayName = _s(data['displayName']),
      type = _s(data['type']),
      broadcasterType = _s(data['broadcasterType']),
      description = _s(data['description']),
      profileImageUrl = _s(data['profileImageUrl']),
      offlineImageUrl = _s(data['offlineImageUrl']),
      createdAt = _date(data['createdAt']);
  final String id,
      login,
      displayName,
      type,
      broadcasterType,
      description,
      profileImageUrl,
      offlineImageUrl;
  final DateTime? createdAt;
}

final class TwitchStream {
  TwitchStream.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      userId = _s(data['userId']),
      userLogin = _s(data['userLogin']),
      userName = _s(data['userName']),
      gameId = _s(data['gameId']),
      gameName = _s(data['gameName']),
      type = _s(data['type']),
      title = _s(data['title']),
      viewerCount = _i(data['viewerCount']),
      startedAt = _date(data['startedAt']),
      language = _s(data['language']),
      thumbnailTemplate = _s(data['thumbnailUrl']),
      tags = _strings(data['tags']),
      isMature = _b(data['isMature']);
  final String id,
      userId,
      userLogin,
      userName,
      gameId,
      gameName,
      type,
      title,
      language,
      thumbnailTemplate;
  final int viewerCount;
  final DateTime? startedAt;
  final List<String> tags;
  final bool isMature;

  /// Fills the `{width}x{height}` template.
  String thumbnail(int width, int height) => thumbnailTemplate
      .replaceAll('{width}', '$width')
      .replaceAll('{height}', '$height');
}

final class TwitchCategory {
  TwitchCategory.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      name = _s(data['name']),
      boxArtTemplate = _s(data['boxArtUrl']),
      igdbId = _so(data['igdbId']);
  final String id, name, boxArtTemplate;
  final String? igdbId;
  String boxArt(int width, int height) => boxArtTemplate
      .replaceAll('{width}', '$width')
      .replaceAll('{height}', '$height');
}

final class TwitchSearchChannel {
  TwitchSearchChannel.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      login = _s(data['login']),
      displayName = _s(data['displayName']),
      gameId = _s(data['gameId']),
      gameName = _s(data['gameName']),
      isLive = _b(data['isLive']),
      title = _s(data['title']),
      thumbnailUrl = _s(data['thumbnailUrl']),
      tags = _strings(data['tags']),
      startedAt = _date(data['startedAt']),
      language = _s(data['language']);
  final String id,
      login,
      displayName,
      gameId,
      gameName,
      title,
      thumbnailUrl,
      language;
  final bool isLive;
  final List<String> tags;
  final DateTime? startedAt;
}

final class TwitchChannel {
  TwitchChannel.fromJson(Map<String, dynamic> data)
    : broadcasterId = _s(data['broadcasterId']),
      broadcasterLogin = _s(data['broadcasterLogin']),
      broadcasterName = _s(data['broadcasterName']),
      language = _s(data['language']),
      gameId = _s(data['gameId']),
      gameName = _s(data['gameName']),
      title = _s(data['title']),
      delay = _i(data['delay']),
      tags = _strings(data['tags']),
      contentClassificationLabels = _strings(
        data['contentClassificationLabels'],
      ),
      isBrandedContent = _b(data['isBrandedContent']);
  final String broadcasterId,
      broadcasterLogin,
      broadcasterName,
      language,
      gameId,
      gameName,
      title;
  final int delay;
  final List<String> tags;
  final List<String> contentClassificationLabels;
  final bool isBrandedContent;
}

/// One channel of the Live tab's "From channels you follow" strip.
final class TwitchFollowedCarouselItem {
  TwitchFollowedCarouselItem.fromJson(Map<String, dynamic> data)
    : user = TwitchUser.fromJson(_asJson(data['user'])),
      channel = TwitchChannel.fromJson(_asJson(data['channel'])),
      stream = data['stream'] is Map
          ? TwitchStream.fromJson(_asJson(data['stream']))
          : null,
      lastBroadcastAt = _lastBroadcastEnd(data['lastStream']);
  final TwitchUser user;
  final TwitchChannel channel;

  /// The live stream, or null while the channel is offline.
  final TwitchStream? stream;

  /// When the latest archived broadcast ended, or null when it is not known.
  final DateTime? lastBroadcastAt;
  bool get isLive => stream != null;
}

/// One channel the user follows, live or not.
final class TwitchFollowedChannel {
  TwitchFollowedChannel.fromJson(Map<String, dynamic> data)
    : broadcasterId = _s(data['broadcasterId']),
      broadcasterLogin = _s(data['broadcasterLogin']),
      broadcasterName = _s(data['broadcasterName']),
      followedAt = _date(data['followedAt']),
      profile = data['profile'] is Map
          ? TwitchUser.fromJson(_asJson(data['profile']))
          : null;
  final String broadcasterId, broadcasterLogin, broadcasterName;
  final DateTime? followedAt;

  /// The channel's account with its picture, or null when Twitch did not give
  /// it: a closed account, or a failed profile request.
  final TwitchUser? profile;
}

/// The end of a broadcast from its start and its length in seconds.
DateTime? _lastBroadcastEnd(Object? raw) {
  if (raw is! Map) return null;
  final Map<String, dynamic> last = _asJson(raw);
  final DateTime? started = _date(last['startedAt']);
  return started?.add(Duration(seconds: _i(last['durationSeconds'])));
}

final class FollowRelation {
  FollowRelation.fromJson(Map<String, dynamic> data)
    : following = _b(data['following']),
      followedAt = _date(data['followedAt']);
  final bool following;
  final DateTime? followedAt;
}

final class TwitchChannelProfile {
  TwitchChannelProfile.fromJson(Map<String, dynamic> data)
    : user = TwitchUser.fromJson(_asJson(data['user'])),
      channel = TwitchChannel.fromJson(_asJson(data['channel'])),
      stream = data['stream'] is Map
          ? TwitchStream.fromJson(_asJson(data['stream']))
          : null,
      isLive = _b(data['isLive']),
      following = data['following'] is Map
          ? FollowRelation.fromJson(_asJson(data['following']))
          : null;
  final TwitchUser user;
  final TwitchChannel channel;
  final TwitchStream? stream;
  final bool isLive;
  final FollowRelation? following;
}

final class TwitchVod {
  TwitchVod.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      streamId = _so(data['streamId']),
      userId = _s(data['userId']),
      userLogin = _s(data['userLogin']),
      userName = _s(data['userName']),
      title = _s(data['title']),
      description = _s(data['description']),
      createdAt = _date(data['createdAt']),
      publishedAt = _date(data['publishedAt']),
      url = _s(data['url']),
      thumbnailTemplate = _s(data['thumbnailUrl']),
      viewCount = _i(data['viewCount']),
      language = _s(data['language']),
      type = _s(data['type']),
      duration = Duration(seconds: _i(data['durationSeconds']));
  final String id, userId, userLogin, userName, title, description, url;
  final String thumbnailTemplate, language, type;
  final String? streamId;
  final DateTime? createdAt, publishedAt;
  final int viewCount;
  final Duration duration;
  String thumbnail(int width, int height) => thumbnailTemplate
      .replaceAll('{width}', '$width')
      .replaceAll('{height}', '$height');
}

final class TwitchClip {
  TwitchClip.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      url = _s(data['url']),
      embedUrl = _s(data['embedUrl']),
      broadcasterId = _s(data['broadcasterId']),
      broadcasterName = _s(data['broadcasterName']),
      creatorId = _s(data['creatorId']),
      creatorName = _s(data['creatorName']),
      videoId = _so(data['videoId']),
      gameId = _s(data['gameId']),
      language = _s(data['language']),
      title = _s(data['title']),
      viewCount = _i(data['viewCount']),
      createdAt = _date(data['createdAt']),
      thumbnailUrl = _s(data['thumbnailUrl']),
      duration = Duration(
        milliseconds: ((_do(data['durationSeconds']) ?? 0) * 1000).round(),
      ),
      vodOffset = _io(data['vodOffset']),
      isFeatured = _b(data['isFeatured']);
  final String id, url, embedUrl, broadcasterId, broadcasterName, creatorId;
  final String creatorName, gameId, language, title, thumbnailUrl;
  final String? videoId;
  final int viewCount;
  final DateTime? createdAt;
  final Duration duration;
  final int? vodOffset;
  final bool isFeatured;
}

final class TwitchScheduleSegment {
  TwitchScheduleSegment.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      startTime = _date(data['startTime']),
      endTime = _date(data['endTime']),
      title = _s(data['title']),
      canceledUntil = _date(data['canceledUntil']),
      categoryId = _s(data['categoryId']),
      categoryName = _s(data['categoryName']),
      isRecurring = _b(data['isRecurring']);
  final String id, title, categoryId, categoryName;
  final DateTime? startTime, endTime, canceledUntil;
  final bool isRecurring;
}

final class TwitchChannelPageData {
  TwitchChannelPageData.fromJson(Map<String, dynamic> data)
    : user = TwitchUser.fromJson(_asJson(data['user'])),
      channel = TwitchChannel.fromJson(_asJson(data['channel'])),
      stream = data['stream'] is Map
          ? TwitchStream.fromJson(_asJson(data['stream']))
          : null,
      isLive = _b(data['isLive']),
      following = data['following'] is Map
          ? FollowRelation.fromJson(_asJson(data['following']))
          : null,
      followScopeMissing = _b(data['followScopeMissing']),
      followerCount = _io(data['followerCount']),
      recentVideos = _list(data['recentVideos'], TwitchVod.fromJson),
      featuredClips = _list(data['featuredClips'], TwitchClip.fromJson),
      categories = _list(data['categories'], TwitchCategory.fromJson),
      schedule = _list(data['schedule'], TwitchScheduleSegment.fromJson);

  final TwitchUser user;
  final TwitchChannel channel;
  final TwitchStream? stream;
  final bool isLive;
  final FollowRelation? following;
  final bool followScopeMissing;
  final int? followerCount;
  final List<TwitchVod> recentVideos;
  final List<TwitchClip> featuredClips;
  final List<TwitchCategory> categories;
  final List<TwitchScheduleSegment> schedule;
}

final class SendChatResult {
  SendChatResult.fromJson(Map<String, dynamic> data)
    : messageId = _so(data['messageId']),
      isSent = _b(data['isSent']),
      dropCode = data['dropReason'] is Map
          ? _so(_asJson(data['dropReason'])['code'])
          : null,
      dropMessage = data['dropReason'] is Map
          ? _so(_asJson(data['dropReason'])['message'])
          : null;
  final String? messageId, dropCode, dropMessage;
  final bool isSent;
}

// ------------------------------------------------------------------ playlists

final class HlsVariant {
  HlsVariant.fromJson(Map<String, dynamic> data)
    : uri = _s(data['uri']),
      name = _s(data['name']),
      bandwidth = _i(data['bandwidth']),
      averageBandwidth = _io(data['averageBandwidth']),
      width = _io(data['width']),
      height = _io(data['height']),
      frameRate = _do(data['frameRate']),
      codecs = _so(data['codecs']),
      audioOnly = _b(data['audioOnly']),
      isSource = _b(data['isSource']);
  final String uri, name;
  final int bandwidth;
  final int? averageBandwidth, width, height;
  final double? frameRate;
  final String? codecs;
  final bool audioOnly, isSource;
}

final class HlsSegment {
  HlsSegment.fromJson(Map<String, dynamic> data)
    : uri = _s(data['uri']),
      duration = Duration(
        microseconds: ((_do(data['durationSecs']) ?? 0) * 1e6).round(),
      ),
      sequence = _i(data['sequence']),
      discontinuity = _b(data['discontinuity']),
      programDateTime = _so(data['programDateTime']);
  final String uri;
  final Duration duration;
  final int sequence;
  final bool discontinuity;
  final String? programDateTime;
}

final class HlsPlaylistInfo {
  HlsPlaylistInfo.fromJson(Map<String, dynamic> data, {this.livePlaylist})
    : kind = _s(data['kind']),
      variants = List.unmodifiable(
        _rows(data['variants']).map(HlsVariant.fromJson),
      ),
      segments = List.unmodifiable(
        _rows(data['segments']).map(HlsSegment.fromJson),
      ),
      segmentCount = _i(data['segmentCount']),
      targetDuration = Duration(
        microseconds: ((_do(data['targetDurationSecs']) ?? 0) * 1e6).round(),
      ),
      totalDuration = Duration(
        microseconds: ((_do(data['totalDurationSecs']) ?? 0) * 1e6).round(),
      ),
      mediaSequence = _i(data['mediaSequence']),
      isLive = _b(data['isLive']),
      isVod = _b(data['isVod']),
      ended = _b(data['ended']),
      supportsDvr = _b(data['supportsDvr']),
      expiresAt = _epoch(data['expiresAtMs']),
      serverTime = _epoch(((_do(data['serverTimeSecs']) ?? 0) * 1000).round()),
      warnings = _strings(data['warnings']);
  final String kind;
  final List<HlsVariant> variants;
  final List<HlsSegment> segments;

  /// Present only when the local native worker created a live manifest.
  /// Never decoded from a playlist or from resolver-supplied metadata.
  final TwitchLivePlaylist? livePlaylist;
  final int segmentCount, mediaSequence;
  final Duration targetDuration, totalDuration;
  final bool isLive, isVod, ended, supportsDvr;
  final DateTime? expiresAt;

  /// Twitch's clock when it wrote this media playlist, UTC. Null when the
  /// playlist does not say, and for a master playlist.
  final DateTime? serverTime;
  final List<String> warnings;
  bool get isMaster => kind == 'master';
}

// ------------------------------------------------------------------- playback

final class PlaybackCapabilities {
  PlaybackCapabilities.fromJson(Map<String, dynamic> data)
    : isLive = _b(data['isLive']),
      canSeek = _b(data['canSeek']),
      canChangeSpeed = _b(data['canChangeSpeed']),
      hasLiveEdge = _b(data['hasLiveEdge']),
      supportsDvr = _b(data['supportsDvr']),
      supportsAudioOnly = _b(data['supportsAudioOnly']),
      latencyProfile = _s(data['latencyProfile']);
  final bool isLive,
      canSeek,
      canChangeSpeed,
      hasLiveEdge,
      supportsDvr,
      supportsAudioOnly;
  final String latencyProfile;
}

final class QualityVariant {
  QualityVariant.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      label = _s(data['label']),
      uri = _s(data['uri']),
      bandwidth = _i(data['bandwidth']),
      width = _io(data['width']),
      height = _io(data['height']),
      frameRate = _do(data['frameRate']),
      audioOnly = _b(data['audioOnly']),
      isSource = _b(data['isSource']);
  final String id, label, uri;
  final int bandwidth;
  final int? width, height;
  final double? frameRate;
  final bool audioOnly, isSource;
}

final class RecoveryMetadata {
  RecoveryMetadata.fromJson(Map<String, dynamic> data)
    : resolver = _s(data['resolver']),
      endpointId = _so(data['endpointId']),
      attempts = _i(data['attempts']),
      failoverFrom = _strings(data['failoverFrom']),
      retryable = _b(data['retryable']),
      refreshBefore = _epoch(data['refreshBeforeMs']),
      warnings = _strings(data['warnings']);
  final String resolver;
  final String? endpointId;
  final int attempts;
  final List<String> failoverFrom, warnings;
  final bool retryable;
  final DateTime? refreshBefore;
}

/// What the player needs: a source uri plus headers, never credentials.
final class ResolvedPlaybackSource {
  ResolvedPlaybackSource.fromJson(Map<String, dynamic> data)
    : sourceUri = _s(data['sourceUri']),
      mediaType = _s(data['mediaType']),
      qualityVariants = List.unmodifiable(
        _rows(data['qualityVariants']).map(QualityVariant.fromJson),
      ),
      expiresAt = _epoch(data['expiresAtMs']),
      isLive = _b(data['isLive']),
      isVod = _b(data['isVod']),
      supportsDvr = _b(data['supportsDvr']),
      capabilities = PlaybackCapabilities.fromJson(
        _asJson(data['capabilities']),
      ),
      sessionId = _s(data['sessionId']),
      headers = Map.unmodifiable({
        for (final e in _asJson(data['headers']).entries)
          if (e.value is String) e.key: e.value as String,
      }),
      recovery = RecoveryMetadata.fromJson(_asJson(data['recoveryMetadata']));
  final String sourceUri, mediaType, sessionId;
  final List<QualityVariant> qualityVariants;
  final DateTime? expiresAt;
  final bool isLive, isVod, supportsDvr;
  final PlaybackCapabilities capabilities;
  final Map<String, String> headers;
  final RecoveryMetadata recovery;
}

/// A custom endpoint profile. The url is either a bare base
/// (`https://host[/prefix]`, expanded to `/live/<channel>?...`) or a template
/// containing `$channelName` or `{channelName}`. Credential headers are not
/// accepted by the native core.
final class ResolverEndpointProfile {
  const ResolverEndpointProfile({
    required this.id,
    required this.url,
    this.name,
    this.priority = 100,
    this.enabled = true,
    this.connectTimeout = const Duration(seconds: 6),
    this.headers = const {},
    this.healthUrl,
  });
  final String id, url;
  final String? name, healthUrl;
  final int priority;
  final bool enabled;
  final Duration connectTimeout;
  final Map<String, String> headers;

  Map<String, Object?> toJson() => {
    'id': id,
    'url': url,
    if (name != null) 'name': name,
    'priority': priority,
    'enabled': enabled,
    'connectTimeoutMs': connectTimeout.inMilliseconds,
    if (headers.isNotEmpty) 'headers': headers,
    if (healthUrl != null) 'healthUrl': healthUrl,
  };
}

final class ResolverPolicy {
  const ResolverPolicy({
    this.selectedProfile,
    this.autoFailover = false,
    this.maxRetries = 1,
    this.retryBase = const Duration(milliseconds: 300),
    this.retryCap = const Duration(seconds: 3),
    this.failureThreshold = 3,
    this.cooldown = const Duration(seconds: 30),
    this.healthInterval = Duration.zero,
  });
  final String? selectedProfile;
  final bool autoFailover;
  final int maxRetries, failureThreshold;
  final Duration retryBase, retryCap, cooldown, healthInterval;

  Map<String, Object?> toJson() => {
    if (selectedProfile != null) 'selectedProfile': selectedProfile,
    'autoFailover': autoFailover,
    'maxRetries': maxRetries,
    'retryBaseMs': retryBase.inMilliseconds,
    'retryCapMs': retryCap.inMilliseconds,
    'failureThreshold': failureThreshold,
    'cooldownMs': cooldown.inMilliseconds,
    'healthIntervalMs': healthInterval.inMilliseconds,
  };
}

/// Controlled fixture for CI and local development.
final class ResolverFixture {
  const ResolverFixture({
    required this.key,
    required this.sourceUri,
    this.kind = 'live',
    this.playlist,
    this.supportsDvr,
    this.headers = const {},
  });
  final String key, sourceUri, kind;
  final String? playlist;
  final bool? supportsDvr;
  final Map<String, String> headers;

  Map<String, Object?> toJson() => {
    'kind': kind,
    'key': key,
    'sourceUri': sourceUri,
    if (playlist != null) 'playlist': playlist,
    if (supportsDvr != null) 'supportsDvr': supportsDvr,
    if (headers.isNotEmpty) 'headers': headers,
  };
}

final class EndpointHealthStatus {
  EndpointHealthStatus.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      name = _s(data['name']),
      priority = _i(data['priority']),
      enabled = _b(data['enabled']),
      state = _s(data['state']),
      consecutiveFailures = _i(data['consecutiveFailures']),
      cooldownRemaining = Duration(
        milliseconds: _i(data['cooldownRemainingMs']),
      ),
      lastError = _so(data['lastError']),
      lastLatency = data['lastLatencyMs'] is num
          ? Duration(milliseconds: _i(data['lastLatencyMs']))
          : null,
      successes = _i(data['successes']),
      failures = _i(data['failures']);
  final String id, name, state;
  final int priority, consecutiveFailures, successes, failures;
  final bool enabled;
  final Duration cooldownRemaining;
  final String? lastError;
  final Duration? lastLatency;
}

final class EndpointHealthReport {
  EndpointHealthReport.fromJson(Map<String, dynamic> data)
    : providerActive = _b(data['active']),
      checked = _b(data['checked']),
      endpoints = List.unmodifiable(
        _rows(data['endpoints']).map(EndpointHealthStatus.fromJson),
      );
  final bool providerActive, checked;
  final List<EndpointHealthStatus> endpoints;
}

final class ResolverSummary {
  ResolverSummary.fromJson(Map<String, dynamic> data)
    : fixtures = _i(data['fixtures']),
      endpoints = _i(data['endpoints']),
      providerActive = _b(data['active']);
  final int fixtures, endpoints;
  final bool providerActive;
}

// ------------------------------------------------------------- request filter

/// Opt-in request filter. Disabled unless `enabled` is true; the built-in
/// domain list is a convenience, the allowlist always wins.
final class RequestFilterConfig {
  const RequestFilterConfig({
    this.enabled = false,
    this.builtin = true,
    this.block = const [],
    this.allow = const [],
  });
  final bool enabled, builtin;
  final List<String> block, allow;
  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'builtin': builtin,
    'block': block,
    'allow': allow,
  };
}

final class RequestFilterStats {
  RequestFilterStats.fromJson(Map<String, dynamic> data)
    : enabled = _b(data['enabled']),
      builtin = _b(data['builtin']),
      blockedCount = _i(data['blockedCount']),
      allowedCount = _i(data['allowedCount']),
      domainRules = _i(data['domainRules']),
      urlRules = _i(data['urlRules']),
      allowRules = _i(data['allowRules']),
      builtinRules = _i(data['builtinRules']);
  final bool enabled, builtin;
  final int blockedCount,
      allowedCount,
      domainRules,
      urlRules,
      allowRules,
      builtinRules;
}

final class FilterDecision {
  FilterDecision.fromJson(Map<String, dynamic> data)
    : allowed = _b(data['allowed']),
      reason = _s(data['reason']);
  final bool allowed;
  final String reason;
}

// ----------------------------------------------------------------------- chat

final class ChatBadge {
  ChatBadge.fromJson(Map<String, dynamic> data)
    : setId = _s(data['setId']),
      id = _s(data['id']),
      info = _s(data['info']);

  /// Built by the binary decoder (`decodeFtb1Poll`), which has no JSON tree.
  const ChatBadge._(this.setId, this.id, this.info);
  final String setId, id, info;
}

final class ChatReply {
  ChatReply.fromJson(Map<String, dynamic> data)
    : parentMessageId = _s(data['parentMessageId']),
      parentUserId = _so(data['parentUserId']),
      parentUserLogin = _so(data['parentUserLogin']),
      parentMessageBody = _so(data['parentMessageBody']),
      threadMessageId = _so(data['threadMessageId']);

  /// Built by the binary decoder; empty optional strings are already `null`.
  const ChatReply._({
    required this.parentMessageId,
    this.parentUserId,
    this.parentUserLogin,
    this.parentMessageBody,
    this.threadMessageId,
  });
  final String parentMessageId;
  final String? parentUserId,
      parentUserLogin,
      parentMessageBody,
      threadMessageId;
}

/// One piece of a chat message. Unknown fragment types are preserved as
/// [UnknownChatFragment] so new Twitch types never break rendering.
sealed class ChatFragment {
  const ChatFragment();

  factory ChatFragment.fromJson(Map<String, dynamic> data) {
    switch (_s(data['type'])) {
      case 'text':
        return TextChatFragment(_s(data['text']));
      case 'emote':
        return EmoteChatFragment(
          id: _s(data['id']),
          name: _s(data['name']),
          url: _s(data['url']),
          animated: _b(data['animated']),
        );
      case 'gif':
        return GifChatFragment(
          id: _s(data['id']),
          asset: _s(data['asset']),
          width: _io(data['width']),
          height: _io(data['height']),
          previewUrl: _so(data['previewUrl']),
        );
      case 'cheermote':
        return CheermoteChatFragment(
          prefix: _s(data['prefix']),
          bits: _i(data['bits']),
          tier: _i(data['tier']),
          text: _s(data['text']),
        );
      case 'mention':
        return MentionChatFragment(
          userId: _so(data['userId']),
          login: _so(data['login']),
          name: _so(data['name']),
          text: _s(data['text']),
        );
      case 'link':
        return LinkChatFragment(url: _s(data['url']), text: _s(data['text']));
      default:
        return UnknownChatFragment(
          rawType: _s(data['rawType'], _s(data['type'])),
          fallbackText: _s(data['fallbackText']),
        );
    }
  }

  /// Text to show when the fragment cannot be rendered richly.
  String get plainText;
}

final class TextChatFragment extends ChatFragment {
  const TextChatFragment(this.text);
  final String text;
  @override
  String get plainText => text;
}

final class EmoteChatFragment extends ChatFragment {
  const EmoteChatFragment({
    required this.id,
    required this.name,
    required this.url,
    required this.animated,
  });
  final String id, name, url;
  final bool animated;
  @override
  String get plainText => name;
}

final class GifChatFragment extends ChatFragment {
  const GifChatFragment({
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
}

final class CheermoteChatFragment extends ChatFragment {
  const CheermoteChatFragment({
    required this.prefix,
    required this.bits,
    required this.tier,
    required this.text,
  });
  final String prefix, text;
  final int bits, tier;
  @override
  String get plainText => text;
}

final class MentionChatFragment extends ChatFragment {
  const MentionChatFragment({
    this.userId,
    this.login,
    this.name,
    required this.text,
  });
  final String? userId, login, name;
  final String text;
  @override
  String get plainText => text;
}

final class LinkChatFragment extends ChatFragment {
  const LinkChatFragment({required this.url, required this.text});
  final String url, text;
  @override
  String get plainText => text;
}

final class UnknownChatFragment extends ChatFragment {
  const UnknownChatFragment({
    required this.rawType,
    required this.fallbackText,
  });
  final String rawType, fallbackText;
  @override
  String get plainText => fallbackText;
}

final class NormalizedChatMessage {
  NormalizedChatMessage.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      channelId = _s(data['channelId']),
      channelLogin = _s(data['channelLogin']),
      userId = _s(data['userId']),
      login = _s(data['login']),
      displayName = _s(data['displayName']),
      color = _so(data['color']),
      badges = List.unmodifiable(_rows(data['badges']).map(ChatBadge.fromJson)),
      fragments = List.unmodifiable(
        _rows(data['fragments']).map(ChatFragment.fromJson),
      ),
      text = _s(data['text']),
      messageType = _s(data['messageType'], 'text'),
      reply = data['reply'] is Map
          ? ChatReply.fromJson(_asJson(data['reply']))
          : null,
      bits = _io(data['bits']),
      receivedAt = _epoch(data['receivedAtMs']),
      truncated = _b(data['truncated']);

  /// Built by the binary decoder; mirrors [NormalizedChatMessage.fromJson].
  const NormalizedChatMessage._({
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
    required this.receivedAt,
    required this.truncated,
  });
  final String id, channelId, channelLogin, userId, login, displayName, text;
  final String messageType;
  final String? color;
  final List<ChatBadge> badges;
  final List<ChatFragment> fragments;
  final ChatReply? reply;
  final int? bits;
  final DateTime? receivedAt;
  final bool truncated;
}

/// One entry of a chat batch, in arrival order.
sealed class ChatItem {
  const ChatItem();

  factory ChatItem.fromJson(Map<String, dynamic> data) {
    switch (_s(data['kind'])) {
      case 'message':
        return ChatMessageItem(NormalizedChatMessage.fromJson(data));
      case 'deletion':
        return ChatDeletionItem(
          messageId: _s(data['messageId']),
          userId: _so(data['userId']),
          login: _so(data['login']),
        );
      case 'clear':
        return ChatClearItem(
          userId: _so(data['userId']),
          login: _so(data['login']),
        );
      case 'notice':
        return ChatNoticeItem(
          noticeType: _s(data['noticeType']),
          systemMessage: _s(data['systemMessage']),
          text: _s(data['text']),
          messageId: _so(data['messageId']),
          login: _so(data['login']),
          displayName: _so(data['displayName']),
        );
      default:
        return ChatUnknownItem(_s(data['kind']));
    }
  }
}

final class ChatMessageItem extends ChatItem {
  const ChatMessageItem(this.message);
  final NormalizedChatMessage message;
}

final class ChatDeletionItem extends ChatItem {
  const ChatDeletionItem({required this.messageId, this.userId, this.login});
  final String messageId;
  final String? userId, login;
}

/// `userId == null` clears the whole chat; otherwise one user's messages.
final class ChatClearItem extends ChatItem {
  const ChatClearItem({this.userId, this.login});
  final String? userId, login;
  bool get clearsAll => userId == null;
}

final class ChatNoticeItem extends ChatItem {
  const ChatNoticeItem({
    required this.noticeType,
    required this.systemMessage,
    required this.text,
    this.messageId,
    this.login,
    this.displayName,
  });
  final String noticeType, systemMessage, text;
  final String? messageId, login, displayName;
}

final class ChatUnknownItem extends ChatItem {
  const ChatUnknownItem(this.kind);
  final String kind;
}

final class ChatBatchEvent {
  ChatBatchEvent.fromJson(Map<String, dynamic> data)
    : sessionId = _s(data['sessionId']),
      generation = _i(data['generation']),
      items = List.unmodifiable(_rows(data['items']).map(ChatItem.fromJson));

  /// Built by the binary decoder.
  const ChatBatchEvent._({
    required this.sessionId,
    required this.generation,
    required this.items,
  });
  final String sessionId;
  final int generation;
  final List<ChatItem> items;
}

/// `state`: `connecting`, `connected`, `reconnecting`, `error` or `closed`.
///
/// [code] says why the session is in that state: `reconnecting`, `error` and `closed` always
/// carry one. It is a word of a closed vocabulary, never prose, so it is compared (exactly,
/// never searched for substrings) and never shown as it is:
///
/// * what Twitch or the account refused: `unauthorized`, `forbidden`, `not_configured`,
///   `invalid_request`;
/// * why a connection was lost and is being retried, or was given up on after too many
///   attempts: `keepalive_timeout`, `connect_timeout`, `socket_error`, `server_error`, ...;
/// * how a session ended: `left` (asked for), `switched` (another channel was joined),
///   `worker_crashed` (the background worker died).
final class ChatSessionEvent {
  ChatSessionEvent.fromJson(Map<String, dynamic> data)
    : sessionId = _s(data['sessionId']),
      generation = _i(data['generation']),
      channel = _s(data['channel']),
      state = _s(data['state']),
      code = _so(data['code']);
  const ChatSessionEvent.local({
    required this.sessionId,
    required this.generation,
    required this.channel,
    required this.state,
    this.code,
  });

  /// Built by the binary decoder; an empty `code` is already `null`.
  const ChatSessionEvent._({
    required this.sessionId,
    required this.generation,
    required this.channel,
    required this.state,
    this.code,
  });
  final String sessionId, channel, state;
  final int generation;
  final String? code;
}

final class ChatSession {
  ChatSession.fromJson(Map<String, dynamic> data)
    : sessionId = _s(data['sessionId']),
      generation = _i(data['generation']),
      channel = _s(data['channel']),
      displayName = _s(data['displayName']),
      broadcasterId = _s(data['broadcasterId']);
  final String sessionId, channel, displayName, broadcasterId;
  final int generation;
}

/// An emote of a service other than Twitch. Twitch does not know it, so in a
/// message it is an ordinary word: [name], matched exactly.
final class ThirdPartyEmote {
  const ThirdPartyEmote({
    required this.id,
    required this.name,
    required this.url,
    this.width,
    this.height,
    this.animated = false,
    this.zeroWidth = false,
    this.provider = '',
  });

  ThirdPartyEmote.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      name = _s(data['name']),
      url = _s(data['url']),
      width = _io(data['width']),
      height = _io(data['height']),
      animated = _b(data['animated']),
      zeroWidth = _b(data['zeroWidth']),
      provider = _s(data['provider']);
  final String id, name, url;

  /// The size of the picture at [url], when the service says it.
  final int? width, height;
  final bool animated;

  /// Made to be drawn over the emote before it instead of beside it.
  final bool zeroWidth;

  /// The service it comes from: `7tv`, `bttv` or `ffz`.
  final String provider;
}

/// The services by how much their names count, least first. One that is not
/// listed counts less than all of them.
const List<String> _emoteProviders = ['ffz', 'bttv', '7tv'];

/// The third-party emotes that work in one channel's chat.
final class ChannelEmotes {
  ChannelEmotes({
    List<ThirdPartyEmote> global = const [],
    List<ThirdPartyEmote> channel = const [],
  }) : global = List.unmodifiable(global),
       channel = List.unmodifiable(channel);

  ChannelEmotes.fromJson(Map<String, dynamic> data)
    : global = _list(data['global'], ThirdPartyEmote.fromJson),
      channel = _list(data['channel'], ThirdPartyEmote.fromJson);

  /// The ones every channel has, and the ones this channel chose.
  final List<ThirdPartyEmote> global, channel;

  /// The emote each name stands for. A channel's own one always takes a name over
  /// from a global one. Between services 7TV comes before BTTV and BTTV before
  /// FFZ, in whatever order the lists hold them.
  late final Map<String, ThirdPartyEmote> byName = Map.unmodifiable({
    ..._winners(global),
    ..._winners(channel),
  });

  static Map<String, ThirdPartyEmote> _winners(List<ThirdPartyEmote> emotes) {
    int rank(ThirdPartyEmote emote) => _emoteProviders.indexOf(emote.provider);
    final winners = <String, ThirdPartyEmote>{};
    for (final emote in emotes) {
      final known = winners[emote.name];
      if (known == null || rank(emote) > rank(known)) {
        winners[emote.name] = emote;
      }
    }
    return winners;
  }
}

/// One of Twitch's own emotes. In a message it is the word [name], which Twitch
/// shows as the emote when the sender may use it.
final class TwitchEmote {
  const TwitchEmote({
    required this.id,
    required this.name,
    required this.url,
    this.animated = false,
    this.emoteType = '',
    this.ownerId,
  });

  TwitchEmote.fromJson(Map<String, dynamic> data)
    : id = _s(data['id']),
      name = _s(data['name']),
      url = _s(data['url']),
      animated = _b(data['animated']),
      emoteType = _s(data['emoteType']),
      ownerId = _so(data['ownerId']);
  final String id, name, url;
  final bool animated;

  /// Twitch's own word for where it comes from, such as `subscriptions`,
  /// `follower`, `bitstier` or `globals`.
  final String emoteType;

  /// The channel it belongs to, if it belongs to one.
  final String? ownerId;
}

/// Twitch's own emotes for one channel's chat. Each emote is in one list only.
final class TwitchEmoteCatalog {
  const TwitchEmoteCatalog({
    this.hasUserScope = false,
    this.userComplete = false,
    this.partial = false,
    this.user = const [],
    this.channel = const [],
    this.global = const [],
  });

  TwitchEmoteCatalog.fromJson(Map<String, dynamic> data)
    : hasUserScope = _b(data['hasUserScope']),
      userComplete = _b(data['userComplete']),
      partial = _b(data['partial']),
      user = _list(data['user'], TwitchEmote.fromJson),
      channel = _list(data['channel'], TwitchEmote.fromJson),
      global = _list(data['global'], TwitchEmote.fromJson);

  /// Whether the sign-in includes `user:read:emotes`. Without it [user] is empty.
  final bool hasUserScope;

  /// Whether [user] is everything the account can use. It has an upper limit.
  final bool userComplete;

  /// Whether a list is short because Twitch did not answer for it.
  final bool partial;

  /// What the account can use here besides [global], this channel's first; what
  /// else this channel has; and what everybody can use.
  final List<TwitchEmote> user, channel, global;
}

final class ChatSessionMetrics {
  ChatSessionMetrics.fromJson(Map<String, dynamic> data)
    : queueDepth = _i(data['queueDepth']),
      maxQueueDepth = _i(data['maxQueueDepth']),
      droppedMessages = _i(data['droppedMessages']),
      droppedRetained = _i(data['droppedRetained']),
      eventsProcessed = _i(data['eventsProcessed']),
      duplicates = _i(data['duplicates']),
      staleRejected = _i(data['staleRejected']),
      batchesEmitted = _i(data['batchesEmitted']),
      delivered = _i(data['delivered']),
      reconnects = _i(data['reconnects']),
      keepaliveTimeouts = _i(data['keepaliveTimeouts']),
      malformed = _i(data['malformed']),
      resyncEpochs = _i(data['resyncEpochs']),
      resyncRequired = _b(data['resyncRequired']);

  /// Built by the binary decoder.
  const ChatSessionMetrics._({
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
      malformed;

  /// Overflow bursts since the metrics were last reset (a new session resets
  /// them); each one produced one [ChatResyncEvent].
  final int resyncEpochs;

  /// True while a [ChatResyncEvent] is latched in the core and has not been
  /// delivered yet.
  final bool resyncRequired;
}

/// Out-of-band signal that the core had to shed retained events (deletions,
/// clears, notices) because its retained queue overflowed. EventSub does not
/// replay, so the lost moderation state cannot be recovered from the stream:
/// the app must re-synchronize from authoritative sources (see
/// `docs/twitch-ffi-safety.md`). It is delivered at most once per overflow
/// burst, ahead of every other event, and is never dropped itself.
final class ChatResyncEvent {
  ChatResyncEvent.fromJson(Map<String, dynamic> data)
    : sessionId = _s(data['sessionId']),
      generation = _i(data['generation']),
      epoch = _i(data['epoch']),
      reason = _s(data['reason']),
      droppedRetained = _i(data['droppedRetained']),
      replaySupported = _b(data['replaySupported']);

  /// Built by the binary decoder, and by the client when it has to report a
  /// loss of its own (see [epoch]).
  const ChatResyncEvent._({
    required this.sessionId,
    required this.generation,
    required this.epoch,
    required this.reason,
    required this.droppedRetained,
    required this.replaySupported,
  });

  final String sessionId, reason;
  final int generation;

  /// Monotonic for the lifetime of the native worker: the n-th overflow burst.
  /// `0` marks a resync the Dart side raised itself (the core's own epochs
  /// start at 1), see `TwitchClient.binaryDecodeFailures`.
  final int epoch;

  /// Retained events lost since the previous resync event.
  final int droppedRetained;

  /// Always `false` today: the dropped events cannot be replayed.
  final bool replaySupported;
}

final class EndpointHealthEvent {
  EndpointHealthEvent.fromJson(Map<String, dynamic> data)
    : endpoints = List.unmodifiable(
        _rows(data['endpoints']).map(EndpointHealthStatus.fromJson),
      );
  final List<EndpointHealthStatus> endpoints;
}

final class ChatLoadReport {
  ChatLoadReport.fromJson(Map<String, dynamic> data)
    : ratePerSec = _i(data['ratePerSec']),
      produced = _i(data['produced']),
      delivered = _i(data['delivered']),
      droppedMessages = _i(data['droppedMessages']),
      droppedRetained = _i(data['droppedRetained']),
      retainedProduced = _i(data['retainedProduced']),
      retainedDelivered = _i(data['retainedDelivered']),
      ordered = _b(data['ordered']),
      maxQueueDepth = _i(data['maxQueueDepth']),
      maxLatency = Duration(milliseconds: _i(data['maxLatencyMs']));
  final int ratePerSec,
      produced,
      delivered,
      droppedMessages,
      droppedRetained,
      retainedProduced,
      retainedDelivered,
      maxQueueDepth;
  final bool ordered;
  final Duration maxLatency;
}
