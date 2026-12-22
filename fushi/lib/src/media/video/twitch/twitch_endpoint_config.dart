/// The user's live resolver configuration: endpoint profiles, the routing
/// policy and the request filter.
///
/// Fushi ships **no** endpoint of its own. Every profile is typed in by the
/// user (an HTTPS base address or a URL template with `$channelName` or
/// `{channelName}`), so this file holds only the model, the validation that
/// mirrors what the native core enforces (so a mistake is explained before it
/// reaches the core) and the storage codecs. It never logs or prints a URL: a
/// profile address may embed a private key, so [twitchRedactEndpointUrl] is the
/// only form that may be shown.
///
/// Pure Dart: no Flutter, no storage, no native library.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:fushi_twitch/fushi_twitch.dart'
    show RequestFilterConfig, ResolverEndpointProfile, ResolverPolicy;

/// Request headers the core accepts on a profile (credential headers are
/// refused there).
const Set<String> kTwitchEndpointAllowedHeaders = <String>{
  'user-agent',
  'referer',
  'origin',
  'accept-language',
};

/// Most profiles kept.
const int kTwitchMaxEndpointProfiles = 16;
const int kTwitchEndpointIdMaxLength = 64;
const int kTwitchEndpointNameMaxLength = 64;
const int kTwitchEndpointUrlMaxLength = 2048;
const int kTwitchEndpointHeaderValueMaxLength = 512;
const int kTwitchEndpointMinTimeoutMs = 200;
const int kTwitchEndpointMaxTimeoutMs = 60000;
const int kTwitchEndpointDefaultTimeoutMs = 6000;
const int kTwitchEndpointPriorityLimit = 10000;
const int kTwitchEndpointDefaultPriority = 100;

/// Most request filter rules kept, and the longest rule.
const int kTwitchFilterMaxRules = 200;
const int kTwitchFilterRuleMaxLength = 256;

/// What is wrong with a profile field. Each value maps to one sentence in
/// `TwitchText.endpointIssue`.
enum TwitchEndpointIssue {
  idEmpty,
  idInvalid,
  idDuplicate,
  nameTooLong,
  urlEmpty,
  urlTooLong,
  urlInvalid,
  urlNotHttps,
  urlHasCredentials,
  urlHasFragment,
  urlQueryWithoutTemplate,
  urlTemplateInHost,
  healthUrlInvalid,
  timeoutOutOfRange,
  priorityOutOfRange,
  headerNotAllowed,
  headerValueInvalid,
  tooManyProfiles,
}

const String _kPlaceholderDollar = r'$channelName';
const String _kPlaceholderBrace = '{channelName}';

/// Whether [url] contains the channel placeholder (`$channelName` or
/// `{channelName}`).
bool twitchUrlHasChannelPlaceholder(String url) =>
    url.contains(_kPlaceholderDollar) || url.contains(_kPlaceholderBrace);

String _withSampleChannel(String url) => url
    .replaceAll(_kPlaceholderDollar, 'channel')
    .replaceAll(_kPlaceholderBrace, 'channel');

bool _hasControlOrSpace(String value) {
  for (final int unit in value.codeUnits) {
    if (unit <= 0x20 || unit == 0x7f) return true;
  }
  return false;
}

bool _hasControl(String value) {
  for (final int unit in value.codeUnits) {
    if (unit < 0x20 || unit == 0x7f) return true;
  }
  return false;
}

final RegExp _idPattern = RegExp(r'^[A-Za-z0-9_.-]+$');

/// The first problem of a profile address (a bare HTTPS base, or a template
/// with the channel placeholder outside the host), or null when it is fine.
///
/// Production rules of the core: HTTPS only, a host, no credentials in the
/// address, no fragment; a bare base carries no query (the core appends its own
/// path and query), a template may.
TwitchEndpointIssue? checkTwitchEndpointUrl(String raw) {
  final String url = raw.trim();
  if (url.isEmpty) return TwitchEndpointIssue.urlEmpty;
  if (url.length > kTwitchEndpointUrlMaxLength) {
    return TwitchEndpointIssue.urlTooLong;
  }
  if (_hasControlOrSpace(url)) return TwitchEndpointIssue.urlInvalid;
  final bool template = twitchUrlHasChannelPlaceholder(url);
  final Uri? uri = Uri.tryParse(_withSampleChannel(url));
  if (uri == null || !uri.hasScheme) return TwitchEndpointIssue.urlInvalid;
  if (uri.scheme != 'https') return TwitchEndpointIssue.urlNotHttps;
  if (uri.host.isEmpty) return TwitchEndpointIssue.urlInvalid;
  if (uri.userInfo.isNotEmpty) return TwitchEndpointIssue.urlHasCredentials;
  if (uri.hasFragment) return TwitchEndpointIssue.urlHasFragment;
  if (template) {
    final int schemeEnd = url.indexOf('://');
    if (schemeEnd < 0) return TwitchEndpointIssue.urlInvalid;
    final int authorityStart = schemeEnd + 3;
    int authorityEnd = url.length;
    for (final String stop in const <String>['/', '?', '#']) {
      final int at = url.indexOf(stop, authorityStart);
      if (at >= 0 && at < authorityEnd) authorityEnd = at;
    }
    if (twitchUrlHasChannelPlaceholder(
      url.substring(authorityStart, authorityEnd),
    )) {
      return TwitchEndpointIssue.urlTemplateInHost;
    }
  } else if (uri.hasQuery) {
    return TwitchEndpointIssue.urlQueryWithoutTemplate;
  }
  return null;
}

/// The first problem of a health-check address, or null. Looser than
/// [checkTwitchEndpointUrl]: any HTTPS address without credentials; the core
/// has the last word.
TwitchEndpointIssue? checkTwitchHealthUrl(String raw) {
  final String url = raw.trim();
  if (url.isEmpty) return null;
  if (url.length > kTwitchEndpointUrlMaxLength || _hasControlOrSpace(url)) {
    return TwitchEndpointIssue.healthUrlInvalid;
  }
  final Uri? uri = Uri.tryParse(_withSampleChannel(url));
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment) {
    return TwitchEndpointIssue.healthUrlInvalid;
  }
  return null;
}

/// What is safe to show about [url]: the scheme and host (and port) only. The
/// path and query may embed a private key and are never displayed or logged.
String twitchRedactEndpointUrl(String url) {
  final Uri? uri = Uri.tryParse(_withSampleChannel(url.trim()));
  if (uri == null || uri.host.isEmpty) return '';
  final String port = uri.hasPort ? ':${uri.port}' : '';
  return '${uri.scheme}://${uri.host}$port';
}

/// One live resolver endpoint profile.
final class TwitchEndpointProfile {
  const TwitchEndpointProfile({
    required this.id,
    required this.url,
    this.name = '',
    this.priority = kTwitchEndpointDefaultPriority,
    this.enabled = true,
    this.connectTimeoutMs = kTwitchEndpointDefaultTimeoutMs,
    this.headers = const <String, String>{},
    this.healthUrl = '',
  });

  /// Stable identifier: letters, digits, `_`, `.`, `-`, at most 64.
  final String id;

  /// A bare HTTPS base, or a template containing the channel placeholder.
  final String url;
  final String name;

  /// Lower runs first (the core clamps it to +-10000).
  final int priority;
  final bool enabled;
  final int connectTimeoutMs;

  /// Only [kTwitchEndpointAllowedHeaders]; lower-case names.
  final Map<String, String> headers;
  final String healthUrl;

  /// What to call it in a list.
  String get label => name.isNotEmpty ? name : id;

  TwitchEndpointProfile copyWith({
    String? id,
    String? url,
    String? name,
    int? priority,
    bool? enabled,
    int? connectTimeoutMs,
    Map<String, String>? headers,
    String? healthUrl,
  }) => TwitchEndpointProfile(
    id: id ?? this.id,
    url: url ?? this.url,
    name: name ?? this.name,
    priority: priority ?? this.priority,
    enabled: enabled ?? this.enabled,
    connectTimeoutMs: connectTimeoutMs ?? this.connectTimeoutMs,
    headers: headers ?? this.headers,
    healthUrl: healthUrl ?? this.healthUrl,
  );

  /// The profile as the native core takes it.
  ResolverEndpointProfile toResolver() => ResolverEndpointProfile(
    id: id,
    url: url,
    name: name.isEmpty ? null : name,
    priority: priority,
    enabled: enabled,
    connectTimeout: Duration(milliseconds: connectTimeoutMs),
    headers: headers,
    healthUrl: healthUrl.isEmpty ? null : healthUrl,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'url': url,
    if (name.isNotEmpty) 'name': name,
    'priority': priority,
    'enabled': enabled,
    'connectTimeoutMs': connectTimeoutMs,
    if (headers.isNotEmpty) 'headers': headers,
    if (healthUrl.isNotEmpty) 'healthUrl': healthUrl,
  };

  /// Tolerant decode: null for anything that is not a profile with an id and
  /// an address; numbers outside their range are clamped, unknown headers are
  /// dropped.
  static TwitchEndpointProfile? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? id = raw['id'];
    final Object? url = raw['url'];
    if (id is! String || url is! String) return null;
    final String cleanId = id.trim();
    final String cleanUrl = url.trim();
    if (cleanId.isEmpty || cleanUrl.isEmpty) return null;
    final Object? name = raw['name'];
    final Object? priority = raw['priority'];
    final Object? enabled = raw['enabled'];
    final Object? timeout = raw['connectTimeoutMs'];
    final Object? health = raw['healthUrl'];
    final Object? headers = raw['headers'];
    return TwitchEndpointProfile(
      id: cleanId,
      url: cleanUrl,
      name: name is String ? name.trim() : '',
      priority: priority is num
          ? priority.toInt().clamp(
              -kTwitchEndpointPriorityLimit,
              kTwitchEndpointPriorityLimit,
            )
          : kTwitchEndpointDefaultPriority,
      enabled: enabled is bool ? enabled : true,
      connectTimeoutMs: timeout is num
          ? timeout.toInt().clamp(
              kTwitchEndpointMinTimeoutMs,
              kTwitchEndpointMaxTimeoutMs,
            )
          : kTwitchEndpointDefaultTimeoutMs,
      headers: headers is Map
          ? _decodeHeaders(headers)
          : const <String, String>{},
      healthUrl: health is String ? health.trim() : '',
    );
  }
}

Map<String, String> _decodeHeaders(Map<Object?, Object?> raw) {
  final Map<String, String> out = <String, String>{};
  for (final MapEntry<Object?, Object?> entry in raw.entries) {
    final Object? key = entry.key;
    final Object? value = entry.value;
    if (key is! String || value is! String) continue;
    final String name = key.trim().toLowerCase();
    if (!kTwitchEndpointAllowedHeaders.contains(name)) continue;
    out[name] = value;
  }
  return Map<String, String>.unmodifiable(out);
}

/// Every problem of [profile], in field order (empty = valid). [otherIds] are
/// the ids of the other profiles, for the uniqueness check.
List<TwitchEndpointIssue> validateTwitchEndpointProfile(
  TwitchEndpointProfile profile, {
  Iterable<String> otherIds = const <String>[],
}) {
  final List<TwitchEndpointIssue> issues = <TwitchEndpointIssue>[];
  if (profile.id.isEmpty) {
    issues.add(TwitchEndpointIssue.idEmpty);
  } else if (profile.id.length > kTwitchEndpointIdMaxLength ||
      !_idPattern.hasMatch(profile.id)) {
    issues.add(TwitchEndpointIssue.idInvalid);
  } else if (otherIds.contains(profile.id)) {
    issues.add(TwitchEndpointIssue.idDuplicate);
  }
  if (profile.name.length > kTwitchEndpointNameMaxLength ||
      _hasControl(profile.name)) {
    issues.add(TwitchEndpointIssue.nameTooLong);
  }
  final TwitchEndpointIssue? url = checkTwitchEndpointUrl(profile.url);
  if (url != null) issues.add(url);
  final TwitchEndpointIssue? health = checkTwitchHealthUrl(profile.healthUrl);
  if (health != null) issues.add(health);
  if (profile.connectTimeoutMs < kTwitchEndpointMinTimeoutMs ||
      profile.connectTimeoutMs > kTwitchEndpointMaxTimeoutMs) {
    issues.add(TwitchEndpointIssue.timeoutOutOfRange);
  }
  if (profile.priority < -kTwitchEndpointPriorityLimit ||
      profile.priority > kTwitchEndpointPriorityLimit) {
    issues.add(TwitchEndpointIssue.priorityOutOfRange);
  }
  for (final MapEntry<String, String> header in profile.headers.entries) {
    if (!kTwitchEndpointAllowedHeaders.contains(header.key.toLowerCase())) {
      issues.add(TwitchEndpointIssue.headerNotAllowed);
    } else if (header.value.isEmpty ||
        header.value.length > kTwitchEndpointHeaderValueMaxLength ||
        _hasControl(header.value)) {
      issues.add(TwitchEndpointIssue.headerValueInvalid);
    }
  }
  return issues;
}

/// The profiles that may be handed to the core: valid, with unique ids, at most
/// [kTwitchMaxEndpointProfiles]. A stored profile that no longer validates is
/// kept in the list (the user can fix it) but not applied.
List<TwitchEndpointProfile> twitchApplicableProfiles(
  Iterable<TwitchEndpointProfile> profiles,
) {
  final Set<String> seen = <String>{};
  final List<TwitchEndpointProfile> out = <TwitchEndpointProfile>[];
  for (final TwitchEndpointProfile profile in profiles) {
    if (out.length >= kTwitchMaxEndpointProfiles) break;
    if (seen.contains(profile.id)) continue;
    if (validateTwitchEndpointProfile(profile).isNotEmpty) continue;
    seen.add(profile.id);
    out.add(profile);
  }
  return List<TwitchEndpointProfile>.unmodifiable(out);
}

/// A profile id that is unused: [base] turned into letters, digits and `-`,
/// then numbered when taken.
String twitchUniqueProfileId(String base, Iterable<String> taken) {
  final StringBuffer slug = StringBuffer();
  for (final int unit in base.trim().toLowerCase().codeUnits) {
    final bool alnum =
        (unit >= 0x30 && unit <= 0x39) || (unit >= 0x61 && unit <= 0x7a);
    slug.write(alnum ? String.fromCharCode(unit) : '-');
  }
  String stem = slug
      .toString()
      .replaceAll(RegExp(r'-{2,}'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  if (stem.isEmpty) stem = 'endpoint';
  if (stem.length > 48) stem = stem.substring(0, 48);
  final Set<String> used = taken.toSet();
  if (!used.contains(stem)) return stem;
  for (int n = 2; n < 1000; n++) {
    final String candidate = '$stem-$n';
    if (!used.contains(candidate)) return candidate;
  }
  return '$stem-${used.length + 1}';
}

/// Encodes the profiles for the secure storage entry.
String encodeTwitchEndpointProfiles(Iterable<TwitchEndpointProfile> profiles) =>
    jsonEncode(<String, Object?>{
      'v': 1,
      'profiles': <Map<String, Object?>>[
        for (final TwitchEndpointProfile profile in profiles) profile.toJson(),
      ],
    });

/// Decodes the stored profiles. Tolerant: anything unreadable yields what could
/// be salvaged (an empty list at worst); duplicate ids keep the first.
List<TwitchEndpointProfile> decodeTwitchEndpointProfiles(String? raw) {
  if (raw == null || raw.isEmpty) return const <TwitchEndpointProfile>[];
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return const <TwitchEndpointProfile>[];
  }
  final Object? list = decoded is Map ? decoded['profiles'] : null;
  if (list is! List) return const <TwitchEndpointProfile>[];
  final Set<String> seen = <String>{};
  final List<TwitchEndpointProfile> out = <TwitchEndpointProfile>[];
  for (final Object? item in list) {
    final TwitchEndpointProfile? profile = TwitchEndpointProfile.fromJson(item);
    if (profile == null || !seen.add(profile.id)) continue;
    out.add(profile);
    if (out.length >= kTwitchMaxEndpointProfiles) break;
  }
  return List<TwitchEndpointProfile>.unmodifiable(out);
}

/// How the core picks, retries and fails over between profiles. The ranges are
/// the core's.
final class TwitchEndpointPolicy {
  const TwitchEndpointPolicy({
    this.selectedProfile,
    this.autoFailover = false,
    this.maxRetries = 1,
    this.retryBaseMs = 300,
    this.retryCapMs = 3000,
    this.failureThreshold = 3,
    this.cooldownMs = 30000,
    this.healthIntervalMs = 0,
  });

  /// The profile id that goes first; null = by priority.
  final String? selectedProfile;
  final bool autoFailover;
  final int maxRetries;
  final int retryBaseMs;
  final int retryCapMs;
  final int failureThreshold;
  final int cooldownMs;

  /// 0 = no periodic health checks, else 5 s to 1 h.
  final int healthIntervalMs;

  static const int maxRetriesLimit = 5;
  static const int retryBaseLimit = 30000;
  static const int retryCapLimit = 120000;
  static const int failureThresholdLimit = 50;
  static const int cooldownLimit = 3600000;
  static const int healthIntervalMin = 5000;
  static const int healthIntervalLimit = 3600000;

  /// The same policy with every number brought into the core's range.
  TwitchEndpointPolicy clamped() {
    final int base = retryBaseMs.clamp(1, retryBaseLimit);
    int health = healthIntervalMs.clamp(0, healthIntervalLimit);
    if (health != 0 && health < healthIntervalMin) health = healthIntervalMin;
    final String? selected = selectedProfile?.trim();
    return TwitchEndpointPolicy(
      selectedProfile: selected == null || selected.isEmpty ? null : selected,
      autoFailover: autoFailover,
      maxRetries: maxRetries.clamp(0, maxRetriesLimit),
      retryBaseMs: base,
      retryCapMs: math.max(base, retryCapMs.clamp(1, retryCapLimit)),
      failureThreshold: failureThreshold.clamp(1, failureThresholdLimit),
      cooldownMs: cooldownMs.clamp(0, cooldownLimit),
      healthIntervalMs: health,
    );
  }

  TwitchEndpointPolicy copyWith({
    String? selectedProfile,
    bool clearSelectedProfile = false,
    bool? autoFailover,
    int? maxRetries,
    int? retryBaseMs,
    int? retryCapMs,
    int? failureThreshold,
    int? cooldownMs,
    int? healthIntervalMs,
  }) => TwitchEndpointPolicy(
    selectedProfile: clearSelectedProfile
        ? null
        : (selectedProfile ?? this.selectedProfile),
    autoFailover: autoFailover ?? this.autoFailover,
    maxRetries: maxRetries ?? this.maxRetries,
    retryBaseMs: retryBaseMs ?? this.retryBaseMs,
    retryCapMs: retryCapMs ?? this.retryCapMs,
    failureThreshold: failureThreshold ?? this.failureThreshold,
    cooldownMs: cooldownMs ?? this.cooldownMs,
    healthIntervalMs: healthIntervalMs ?? this.healthIntervalMs,
  );

  /// The policy as the native core takes it. [availableIds] are the profiles
  /// that are actually applied: a selection that points at nothing is dropped
  /// instead of being refused by the core.
  ResolverPolicy toResolver({Iterable<String>? availableIds}) {
    final TwitchEndpointPolicy safe = clamped();
    final String? selected = safe.selectedProfile;
    final bool known =
        selected != null &&
        (availableIds == null || availableIds.contains(selected));
    return ResolverPolicy(
      selectedProfile: known ? selected : null,
      autoFailover: safe.autoFailover,
      maxRetries: safe.maxRetries,
      retryBase: Duration(milliseconds: safe.retryBaseMs),
      retryCap: Duration(milliseconds: safe.retryCapMs),
      failureThreshold: safe.failureThreshold,
      cooldown: Duration(milliseconds: safe.cooldownMs),
      healthInterval: Duration(milliseconds: safe.healthIntervalMs),
    );
  }

  String encode() => jsonEncode(<String, Object?>{
    'v': 1,
    if (selectedProfile != null) 'selected': selectedProfile,
    'autoFailover': autoFailover,
    'maxRetries': maxRetries,
    'retryBaseMs': retryBaseMs,
    'retryCapMs': retryCapMs,
    'failureThreshold': failureThreshold,
    'cooldownMs': cooldownMs,
    'healthIntervalMs': healthIntervalMs,
  });

  /// Tolerant decode of [encode]'s output; defaults for anything unreadable.
  static TwitchEndpointPolicy decode(String? raw) {
    if (raw == null || raw.isEmpty) return const TwitchEndpointPolicy();
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return const TwitchEndpointPolicy();
    }
    if (decoded is! Map) return const TwitchEndpointPolicy();
    final Map<Object?, Object?> map = decoded;
    int number(String key, int fallback) {
      final Object? value = map[key];
      return value is num ? value.toInt() : fallback;
    }

    final Object? selected = map['selected'];
    final Object? failover = map['autoFailover'];
    return TwitchEndpointPolicy(
      selectedProfile: selected is String ? selected : null,
      autoFailover: failover is bool ? failover : false,
      maxRetries: number('maxRetries', 1),
      retryBaseMs: number('retryBaseMs', 300),
      retryCapMs: number('retryCapMs', 3000),
      failureThreshold: number('failureThreshold', 3),
      cooldownMs: number('cooldownMs', 30000),
      healthIntervalMs: number('healthIntervalMs', 0),
    ).clamped();
  }
}

/// The opt-in request filter (domain and URL rules the native core checks every
/// request it makes against).
final class TwitchFilterSettings {
  const TwitchFilterSettings({
    this.enabled = false,
    this.builtin = true,
    this.block = const <String>[],
    this.allow = const <String>[],
  });

  final bool enabled;

  /// The core's built-in domain list; the allow list always wins over it.
  final bool builtin;
  final List<String> block;
  final List<String> allow;

  TwitchFilterSettings copyWith({
    bool? enabled,
    bool? builtin,
    List<String>? block,
    List<String>? allow,
  }) => TwitchFilterSettings(
    enabled: enabled ?? this.enabled,
    builtin: builtin ?? this.builtin,
    block: block ?? this.block,
    allow: allow ?? this.allow,
  );

  RequestFilterConfig toConfig() => RequestFilterConfig(
    enabled: enabled,
    builtin: builtin,
    block: block,
    allow: allow,
  );

  String encode() => jsonEncode(<String, Object?>{
    'v': 1,
    'enabled': enabled,
    'builtin': builtin,
    'block': block,
    'allow': allow,
  });

  static TwitchFilterSettings decode(String? raw) {
    if (raw == null || raw.isEmpty) return const TwitchFilterSettings();
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return const TwitchFilterSettings();
    }
    if (decoded is! Map) return const TwitchFilterSettings();
    final Object? enabled = decoded['enabled'];
    final Object? builtin = decoded['builtin'];
    return TwitchFilterSettings(
      enabled: enabled is bool ? enabled : false,
      builtin: builtin is bool ? builtin : true,
      block: _decodeRules(decoded['block']),
      allow: _decodeRules(decoded['allow']),
    );
  }
}

List<String> _decodeRules(Object? raw) {
  if (raw is! List) return const <String>[];
  return normalizeTwitchFilterRules(<String>[
    for (final Object? item in raw)
      if (item is String) item,
  ]);
}

/// Trims, drops empty, over-long and duplicate rules and keeps at most
/// [kTwitchFilterMaxRules].
List<String> normalizeTwitchFilterRules(Iterable<String> rules) {
  final Set<String> seen = <String>{};
  final List<String> out = <String>[];
  for (final String rule in rules) {
    final String clean = rule.trim();
    if (clean.isEmpty ||
        clean.length > kTwitchFilterRuleMaxLength ||
        _hasControl(clean)) {
      continue;
    }
    if (!seen.add(clean)) continue;
    out.add(clean);
    if (out.length >= kTwitchFilterMaxRules) break;
  }
  return List<String>.unmodifiable(out);
}

/// One rule per line (the settings text areas).
List<String> parseTwitchFilterRules(String text) =>
    normalizeTwitchFilterRules(const LineSplitter().convert(text));
