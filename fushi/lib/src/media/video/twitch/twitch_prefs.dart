/// Local Twitch preferences: the user's own Client ID, the on/off switch, the
/// feed language toggles, the latency profile, the event transport, and the
/// non-secret parts of the live resolver configuration (routing policy, request
/// filter).
///
/// They live in the app database (`getPref` / `setPref`) as small JSON strings
/// under versioned keys. **No token, no endpoint address and no header value
/// is ever written here**: the credential record belongs to the native client
/// (secure vault) and the endpoint profiles to their own secure entry
/// (`twitch_endpoint_store.dart`). The Client ID is a public identifier of the
/// user's own Twitch application.
///
/// The codec is a set of pure functions so it can be unit-tested without a
/// database; [TwitchPrefsStore] adds the in-memory state, change notification
/// and ordered persistence on top, with the storage injected.
library;

import 'dart:async' show unawaited;
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_languages.dart';
import 'package:fushi/src/media/video/twitch/twitch_proxy_presets.dart';
import 'package:fushi/src/models/preference_keys.dart'
    show kTwitchWebSignInPendingPrefKey;
import 'package:fushi_core/fushi_core.dart' show FushiDatabase;
import 'package:fushi_twitch/fushi_twitch.dart' show TwitchEventTransport;

/// `String`, the user's Twitch application Client ID (empty = not set).
const String kTwitchClientIdKey = 'twitch.client_id.v1';

/// `bool`, default [kTwitchActiveDefault]: the user's master switch.
const String kTwitchActiveKey = 'twitch.active.v1';

/// `List<String>` of Helix language codes; empty = all languages.
const String kTwitchFeedLanguagesKey = 'twitch.feed_languages.v1';

/// The landing tab applies to a fresh Twitch catalog, never to the app shell.
enum TwitchFeedTab {
  following('Following'),
  live('Live'),
  clips('Clips');

  const TwitchFeedTab(this.title);
  final String title;
}

const String kTwitchStartTabKey = 'twitch.start_tab.v1';

/// Where Twitch live streams, videos and clips are played from: the one thing
/// that decides what is contacted (docs/agent/decision-board.md, Round 4).
///
/// The stored strings are frozen; [proxy] keeps the one earlier builds wrote for
/// the same choice.
enum TwitchPlaybackSource {
  /// Straight from Twitch into Fushi's libmpv player: the default. No third
  /// party is contacted.
  twitch('twitch'),

  /// A built-in third-party proxy the user picked ([TwitchPrefsStore.proxyChoice]),
  /// then Twitch itself. Videos and clips come straight from Twitch.
  proxy('proxyPreset'),

  /// The user's own endpoints, then Twitch itself.
  customEndpoint('customEndpoint'),

  /// Twitch's official embedded player only: the core refuses direct playback.
  officialPlayer('officialPlayer');

  const TwitchPlaybackSource(this.storageName);

  /// The stored value.
  final String storageName;

  /// Whether Twitch's internal services may be asked for a stream.
  bool get allowsDirectPlayback => this != officialPlayer;

  /// The core resolver a live stream asks under this source (`auto` asks the
  /// configured proxies or endpoints first), or null when the core is not asked.
  String? get liveResolver => switch (this) {
    twitch => 'direct',
    proxy || customEndpoint => 'auto',
    officialPlayer => null,
  };
}

/// The source a stored value means. Earlier builds stored `automatic` or
/// `proxyPreset`; either counts only with a proxy picked ([proxyChoice], already
/// sanitized), and anything unknown or missing is Twitch itself, so no third
/// party is contacted that the user did not pick.
TwitchPlaybackSource decodeTwitchPlaybackSource(
  String stored, {
  required String proxyChoice,
}) => switch (stored) {
  'proxyPreset' || 'automatic' when proxyChoice != kTwitchProxyNone =>
    TwitchPlaybackSource.proxy,
  'customEndpoint' => TwitchPlaybackSource.customEndpoint,
  'officialPlayer' => TwitchPlaybackSource.officialPlayer,
  _ => TwitchPlaybackSource.twitch,
};

/// `String`, a [TwitchPlaybackSource.storageName].
const String kTwitchPlaybackSourceKey = 'twitch.playback_source.v1';

/// `String`, the picked proxy: a built-in preset id (`kTwitchProxyPresets`),
/// [kTwitchProxyAutomatic], or empty ([kTwitchProxyNone]) for none.
const String kTwitchProxyPresetKey = 'twitch.proxy_preset.v1';

/// `String`, last built-in proxy preset id that resolved cleanly in the automatic
/// order, tried first on the next launch.
const String kTwitchLastWorkingProxyPresetKey =
    'twitch.last_working_proxy_preset.v1';

/// `String`, one of [kTwitchLatencyProfiles].
const String kTwitchLatencyProfileKey = 'twitch.latency_profile.v1';

/// `String`, one of [kTwitchEventTransports].
const String kTwitchEventTransportKey = 'twitch.event_transport.v1';

/// The routing policy of the live resolver (`TwitchEndpointPolicy.encode`).
const String kTwitchPolicyKey = 'twitch.resolver_policy.v1';

/// The request filter (`TwitchFilterSettings.encode`).
const String kTwitchFilterKey = 'twitch.request_filter.v1';

const bool kTwitchActiveDefault = true;

/// Latency profiles handed to the player (`playTwitchLive(latencyProfile:)`).
const String kTwitchLatencyStandard = 'standard';
const String kTwitchLatencyLow = 'low_latency';
const String kTwitchLatencyLowBandwidth = 'low_bandwidth';
const List<String> kTwitchLatencyProfiles = <String>[
  kTwitchLatencyStandard,
  kTwitchLatencyLow,
  kTwitchLatencyLowBandwidth,
];

/// Event transports the settings offer. `auto` lets the client pick the binary
/// lane when the library has it.
const String kTwitchTransportAuto = 'auto';
const String kTwitchTransportBinary = 'binary';
const String kTwitchTransportJson = 'json';
const List<String> kTwitchEventTransports = <String>[
  kTwitchTransportAuto,
  kTwitchTransportBinary,
  kTwitchTransportJson,
];

/// Every stored preference key, for readers and tests.
const List<String> kTwitchPrefKeys = <String>[
  kTwitchClientIdKey,
  kTwitchActiveKey,
  kTwitchFeedLanguagesKey,
  kTwitchStartTabKey,
  kTwitchPlaybackSourceKey,
  kTwitchProxyPresetKey,
  kTwitchLastWorkingProxyPresetKey,
  kTwitchLatencyProfileKey,
  kTwitchEventTransportKey,
  kTwitchPolicyKey,
  kTwitchFilterKey,
];

/// A Twitch application Client ID is a short alphanumeric token; this rejects
/// whitespace, URLs and pasted secrets without being stricter than Twitch.
final RegExp _clientIdPattern = RegExp(r'^[A-Za-z0-9]{8,64}$');

/// Whether [value] looks like a Client ID.
bool isValidTwitchClientId(String value) =>
    _clientIdPattern.hasMatch(value.trim());

/// The event transport the client should use for a stored [value].
TwitchEventTransport twitchEventTransportOf(String value) => switch (value) {
  kTwitchTransportBinary => TwitchEventTransport.dartPortBinary,
  kTwitchTransportJson => TwitchEventTransport.timerJsonFallback,
  _ => TwitchEventTransport.auto,
};

/// A snapshot of every Twitch preference.
final class TwitchPrefsData {
  const TwitchPrefsData({
    this.clientId = '',
    this.active = kTwitchActiveDefault,
    this.startTab = TwitchFeedTab.live,
    this.feedLanguages = const <String>[],
    this.playbackSource = TwitchPlaybackSource.twitch,
    this.proxyChoice = kTwitchProxyNone,
    this.lastWorkingProxyPresetId = '',
    this.latencyProfile = kTwitchLatencyStandard,
    this.eventTransport = kTwitchTransportAuto,
    this.policy = const TwitchEndpointPolicy(),
    this.filter = const TwitchFilterSettings(),
  });

  final String clientId;
  final bool active;
  final TwitchFeedTab startTab;
  final List<String> feedLanguages;
  final TwitchPlaybackSource playbackSource;
  final String proxyChoice;
  final String lastWorkingProxyPresetId;
  final String latencyProfile;
  final String eventTransport;
  final TwitchEndpointPolicy policy;
  final TwitchFilterSettings filter;
}

/// Decodes a stored string value; [fallback] for a missing or unreadable one.
String decodeTwitchString(String? raw, {required String fallback}) {
  if (raw == null) return fallback;
  try {
    final Object? decoded = jsonDecode(raw);
    return decoded is String ? decoded : fallback;
  } on FormatException {
    return fallback;
  }
}

String encodeTwitchString(String value) => jsonEncode(value);

/// Decodes a stored boolean; [fallback] for a missing or unreadable value.
bool decodeTwitchBool(String? raw, {required bool fallback}) {
  if (raw == null) return fallback;
  try {
    final Object? decoded = jsonDecode(raw);
    return decoded is bool ? decoded : fallback;
  } on FormatException {
    return fallback;
  }
}

String encodeTwitchBool(bool value) => jsonEncode(value);

/// Decodes the stored language list into known codes in catalog order.
List<String> decodeTwitchLanguages(String? raw) {
  if (raw == null || raw.isEmpty) return const <String>[];
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return const <String>[];
  }
  if (decoded is! List) return const <String>[];
  return normalizeTwitchLanguages(<String>[
    for (final Object? item in decoded)
      if (item is String) item,
  ]);
}

String encodeTwitchLanguages(Iterable<String> codes) =>
    jsonEncode(normalizeTwitchLanguages(codes));

/// [value] when it is a known latency profile, else the default.
String sanitizeTwitchLatencyProfile(String value) =>
    kTwitchLatencyProfiles.contains(value) ? value : kTwitchLatencyStandard;

/// [value] when it is a known transport, else `auto`.
String sanitizeTwitchEventTransport(String value) =>
    kTwitchEventTransports.contains(value) ? value : kTwitchTransportAuto;

/// Decodes every preference from [raw] (key -> stored string, or null/absent).
TwitchPrefsData decodeTwitchPrefs(
  Map<String, String?> raw, {
  String buildClientId = '',
}) {
  final String clientId = decodeTwitchString(
    raw[kTwitchClientIdKey],
    // Removing an ID persists an explicit empty string, including on builds
    // with a default public ID. Only the first launch uses that default.
    fallback: raw[kTwitchClientIdKey] == null ? buildClientId : '',
  ).trim();
  final String proxyChoice = sanitizeTwitchProxyChoice(
    decodeTwitchString(raw[kTwitchProxyPresetKey], fallback: kTwitchProxyNone),
  );
  return TwitchPrefsData(
    clientId: isValidTwitchClientId(clientId) ? clientId : '',
    active: decodeTwitchBool(
      raw[kTwitchActiveKey],
      fallback: kTwitchActiveDefault,
    ),
    startTab:
        TwitchFeedTab.values.asNameMap()[decodeTwitchString(
          raw[kTwitchStartTabKey],
          fallback: '',
        )] ??
        TwitchFeedTab.live,
    feedLanguages: decodeTwitchLanguages(raw[kTwitchFeedLanguagesKey]),
    playbackSource: decodeTwitchPlaybackSource(
      decodeTwitchString(raw[kTwitchPlaybackSourceKey], fallback: ''),
      proxyChoice: proxyChoice,
    ),
    proxyChoice: proxyChoice,
    lastWorkingProxyPresetId: sanitizeOptionalTwitchProxyPresetId(
      decodeTwitchString(raw[kTwitchLastWorkingProxyPresetKey], fallback: ''),
    ),
    latencyProfile: sanitizeTwitchLatencyProfile(
      decodeTwitchString(
        raw[kTwitchLatencyProfileKey],
        fallback: kTwitchLatencyStandard,
      ),
    ),
    eventTransport: sanitizeTwitchEventTransport(
      decodeTwitchString(
        raw[kTwitchEventTransportKey],
        fallback: kTwitchTransportAuto,
      ),
    ),
    policy: TwitchEndpointPolicy.decode(raw[kTwitchPolicyKey]),
    filter: TwitchFilterSettings.decode(raw[kTwitchFilterKey]),
  );
}

/// Encodes [data] as key -> stored string, for every key in [kTwitchPrefKeys].
Map<String, String> encodeTwitchPrefs(TwitchPrefsData data) => <String, String>{
  kTwitchClientIdKey: encodeTwitchString(data.clientId),
  kTwitchActiveKey: encodeTwitchBool(data.active),
  kTwitchStartTabKey: encodeTwitchString(data.startTab.name),
  kTwitchFeedLanguagesKey: encodeTwitchLanguages(data.feedLanguages),
  kTwitchPlaybackSourceKey: encodeTwitchString(data.playbackSource.storageName),
  kTwitchProxyPresetKey: encodeTwitchString(data.proxyChoice),
  kTwitchLastWorkingProxyPresetKey: encodeTwitchString(
    data.lastWorkingProxyPresetId,
  ),
  kTwitchLatencyProfileKey: encodeTwitchString(data.latencyProfile),
  kTwitchEventTransportKey: encodeTwitchString(data.eventTransport),
  kTwitchPolicyKey: data.policy.encode(),
  kTwitchFilterKey: data.filter.encode(),
};

/// Reads one stored preference (null when absent).
typedef TwitchPrefReader = Future<String?> Function(String key);

/// Writes one preference.
typedef TwitchPrefWriter = Future<void> Function(String key, String value);

/// The Twitch preferences in memory, with change notification.
///
/// Setters change the in-memory value at once (the UI follows immediately),
/// bump [revision], notify, and then persist; writes are serialized so the
/// stored value is always the last one set. A failing write leaves the memory
/// value in place and is otherwise quiet (it carries no data worth showing).
///
/// The list getters return the same immutable object until something changes,
/// so callers may memoize on `identical(...)` or on [revision].
class TwitchPrefsStore extends ChangeNotifier {
  TwitchPrefsStore({
    required TwitchPrefReader read,
    required TwitchPrefWriter write,
    String buildClientId = '',
  }) : _buildClientId = buildClientId,
       _read = read,
       _write = write;

  /// The store on top of the app database.
  factory TwitchPrefsStore.forDatabase(FushiDatabase database) =>
      TwitchPrefsStore(
        read: database.getPref,
        write: database.setPref,
        buildClientId: const String.fromEnvironment('FUSHI_TWITCH_CLIENT_ID'),
      );

  final String _buildClientId;

  final TwitchPrefReader _read;
  final TwitchPrefWriter _write;

  TwitchPrefsData _data = const TwitchPrefsData();
  bool _loaded = false;
  int _revision = 0;
  Future<void>? _loading;
  Future<void> _tail = Future<void>.value();

  /// The stored values have been read (until then the defaults apply).
  bool get loaded => _loaded;

  /// Bumped by every change; a cheap memoization key.
  int get revision => _revision;

  /// The user's Twitch application Client ID; empty = not set.
  String get clientId => _data.clientId;

  /// The user's master switch (off = Twitch is deactivated, nothing starts).
  bool get active => _data.active;

  TwitchFeedTab get startTab => _data.startTab;

  /// The selected feed languages (Helix codes, catalog order). **Empty means
  /// every language.**
  List<String> get feedLanguages => _data.feedLanguages;

  /// Where Twitch is played from (default: straight from Twitch).
  TwitchPlaybackSource get playbackSource => _data.playbackSource;

  /// The picked proxy: a built-in preset id, [kTwitchProxyAutomatic], or
  /// [kTwitchProxyNone]. It only takes part while the source is
  /// [TwitchPlaybackSource.proxy].
  String get proxyChoice => _data.proxyChoice;

  /// The picked built-in proxy preset, or null (none, or the automatic order).
  TwitchProxyPreset? get selectedProxyPreset =>
      twitchProxyPresetById(_data.proxyChoice);

  /// Last built-in proxy preset id that succeeded, or empty string if none yet.
  String get lastWorkingProxyPresetId => _data.lastWorkingProxyPresetId;

  /// Metadata for the last working proxy preset, or null.
  TwitchProxyPreset? get lastWorkingProxyPreset =>
      twitchProxyPresetById(_data.lastWorkingProxyPresetId);

  /// `standard`, `low_latency` or `low_bandwidth`.
  String get latencyProfile => _data.latencyProfile;

  /// `auto`, `binary` or `json` (see [kTwitchEventTransports]).
  String get eventTransport => _data.eventTransport;

  /// The transport as the client takes it.
  TwitchEventTransport get eventTransportMode =>
      twitchEventTransportOf(_data.eventTransport);

  TwitchEndpointPolicy get policy => _data.policy;
  TwitchFilterSettings get filter => _data.filter;

  /// Reads every preference once; concurrent callers share the read. Unreadable
  /// storage keeps the defaults.
  Future<void> load() {
    if (_loaded) return Future<void>.value();
    final Future<void>? running = _loading;
    if (running != null) return running;
    final Future<void> started = _readAll().whenComplete(() => _loading = null);
    _loading = started;
    return started;
  }

  Future<void> _readAll() async {
    final Map<String, String?> raw = <String, String?>{};
    await Future.wait(<Future<void>>[
      for (final String key in kTwitchPrefKeys)
        () async {
          try {
            raw[key] = await _read(key);
          } on Object {
            raw[key] = null;
          }
        }(),
    ]);
    _data = decodeTwitchPrefs(raw, buildClientId: _buildClientId);
    _loaded = true;
    _revision++;
    notifyListeners();
  }

  /// Saves the user's Client ID (empty clears it). Returns false, changing
  /// nothing, for a value that does not look like a Client ID.
  Future<bool> setClientId(String value) async {
    final String id = value.trim();
    if (id.isNotEmpty && !isValidTwitchClientId(id)) return false;
    if (!_loaded) await load();
    if (id == _data.clientId) return true;
    _data = _copy(clientId: id);
    await _changed(kTwitchClientIdKey, encodeTwitchString(id));
    return true;
  }

  // Every other setter that runs before the first read waits for it (and
  // starts it), so the stored values are never overwritten by the defaults
  // and a read never overwrites a change. After the read they are synchronous.

  Future<void> setActive(bool value) {
    if (!_loaded) return load().then((_) => setActive(value));
    if (value == _data.active) return Future<void>.value();
    _data = _copy(active: value);
    return _changed(kTwitchActiveKey, encodeTwitchBool(value));
  }

  Future<void> setStartTab(TwitchFeedTab value) {
    if (!_loaded) return load().then((_) => setStartTab(value));
    if (value == _data.startTab) return Future<void>.value();
    _data = _copy(startTab: value);
    return _changed(kTwitchStartTabKey, encodeTwitchString(value.name));
  }

  /// Replaces the selected feed languages (unknown codes are dropped).
  Future<void> setFeedLanguages(Iterable<String> codes) {
    final List<String> next = normalizeTwitchLanguages(codes);
    if (!_loaded) return load().then((_) => setFeedLanguages(next));
    if (listEquals(next, _data.feedLanguages)) return Future<void>.value();
    _data = _copy(feedLanguages: next);
    return _changed(kTwitchFeedLanguagesKey, encodeTwitchLanguages(next));
  }

  /// Adds [code] to the selection, or removes it when it is selected.
  Future<void> toggleFeedLanguage(String code) {
    if (!_loaded) return load().then((_) => toggleFeedLanguage(code));
    final String key = code.trim().toLowerCase();
    final Set<String> next = <String>{..._data.feedLanguages};
    if (!next.remove(key)) next.add(key);
    return setFeedLanguages(next);
  }

  /// Back to "all languages".
  Future<void> clearFeedLanguages() => setFeedLanguages(const <String>[]);

  /// Chooses a source that needs no further pick. The proxy source is chosen by
  /// picking a proxy ([selectProxy]), never on its own.
  Future<void> setPlaybackSource(TwitchPlaybackSource value) {
    if (!_loaded) return load().then((_) => setPlaybackSource(value));
    if (value == TwitchPlaybackSource.proxy || value == _data.playbackSource) {
      return Future<void>.value();
    }
    _data = _copy(playbackSource: value);
    return _changed(
      kTwitchPlaybackSourceKey,
      encodeTwitchString(value.storageName),
    );
  }

  /// Picks a proxy (a preset id or [kTwitchProxyAutomatic]) and makes the
  /// proxies the source. An unknown value changes nothing.
  Future<void> selectProxy(String choice) {
    final String next = sanitizeTwitchProxyChoice(choice);
    if (!_loaded) return load().then((_) => selectProxy(next));
    if (next == kTwitchProxyNone ||
        (next == _data.proxyChoice &&
            _data.playbackSource == TwitchPlaybackSource.proxy)) {
      return Future<void>.value();
    }
    _data = _copy(
      proxyChoice: next,
      playbackSource: TwitchPlaybackSource.proxy,
    );
    _revision++;
    notifyListeners();
    // The proxy first: a stored source with no proxy beside it means Twitch.
    unawaited(_persist(kTwitchProxyPresetKey, encodeTwitchString(next)));
    return _persist(
      kTwitchPlaybackSourceKey,
      encodeTwitchString(TwitchPlaybackSource.proxy.storageName),
    );
  }

  Future<void> setLastWorkingProxyPresetId(String id) {
    final String next = sanitizeOptionalTwitchProxyPresetId(id);
    if (!_loaded) return load().then((_) => setLastWorkingProxyPresetId(next));
    if (next == _data.lastWorkingProxyPresetId) return Future<void>.value();
    _data = _copy(lastWorkingProxyPresetId: next);
    return _changed(kTwitchLastWorkingProxyPresetKey, encodeTwitchString(next));
  }

  Future<void> setLatencyProfile(String value) {
    final String next = sanitizeTwitchLatencyProfile(value);
    if (!_loaded) return load().then((_) => setLatencyProfile(next));
    if (next == _data.latencyProfile) return Future<void>.value();
    _data = _copy(latencyProfile: next);
    return _changed(kTwitchLatencyProfileKey, encodeTwitchString(next));
  }

  Future<void> setEventTransport(String value) {
    final String next = sanitizeTwitchEventTransport(value);
    if (!_loaded) return load().then((_) => setEventTransport(next));
    if (next == _data.eventTransport) return Future<void>.value();
    _data = _copy(eventTransport: next);
    return _changed(kTwitchEventTransportKey, encodeTwitchString(next));
  }

  Future<void> setPolicy(TwitchEndpointPolicy value) {
    final TwitchEndpointPolicy next = value.clamped();
    if (!_loaded) return load().then((_) => setPolicy(next));
    _data = _copy(policy: next);
    return _changed(kTwitchPolicyKey, next.encode());
  }

  Future<void> setFilter(TwitchFilterSettings value) {
    final TwitchFilterSettings next = value.copyWith(
      block: normalizeTwitchFilterRules(value.block),
      allow: normalizeTwitchFilterRules(value.allow),
    );
    if (!_loaded) return load().then((_) => setFilter(next));
    _data = _copy(filter: next);
    return _changed(kTwitchFilterKey, next.encode());
  }

  TwitchPrefsData _copy({
    String? clientId,
    bool? active,
    TwitchFeedTab? startTab,
    List<String>? feedLanguages,
    TwitchPlaybackSource? playbackSource,
    String? proxyChoice,
    String? lastWorkingProxyPresetId,
    String? latencyProfile,
    String? eventTransport,
    TwitchEndpointPolicy? policy,
    TwitchFilterSettings? filter,
  }) => TwitchPrefsData(
    clientId: clientId ?? _data.clientId,
    active: active ?? _data.active,
    startTab: startTab ?? _data.startTab,
    feedLanguages: feedLanguages ?? _data.feedLanguages,
    playbackSource: playbackSource ?? _data.playbackSource,
    proxyChoice: proxyChoice ?? _data.proxyChoice,
    lastWorkingProxyPresetId:
        lastWorkingProxyPresetId ?? _data.lastWorkingProxyPresetId,
    latencyProfile: latencyProfile ?? _data.latencyProfile,
    eventTransport: eventTransport ?? _data.eventTransport,
    policy: policy ?? _data.policy,
    filter: filter ?? _data.filter,
  );

  Future<void> _changed(String storageKey, String encoded) {
    _revision++;
    notifyListeners();
    return _persist(storageKey, encoded);
  }

  /// Whether a twitch.tv sign-in page was opened and its cookies are not known
  /// to be removed yet. It is the browser's state, not a setting, so it is no
  /// part of [TwitchPrefsData], and a write that fails is reported.
  Future<bool> isWebSignInPending() async => decodeTwitchBool(
    await _read(kTwitchWebSignInPendingPrefKey),
    fallback: false,
  );

  Future<void> setWebSignInPending({required bool pending}) =>
      _write(kTwitchWebSignInPendingPrefKey, encodeTwitchBool(pending));

  /// Writes after every earlier write, so the stored value is the last one set.
  Future<void> _persist(String storageKey, String encoded) {
    final Future<void> write = _tail.then((_) async {
      try {
        await _write(storageKey, encoded);
      } on Object {
        // The in-memory value stands; the next change writes it again.
      }
    });
    _tail = write;
    return write;
  }
}
