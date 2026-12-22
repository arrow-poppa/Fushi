/// Built-in third-party proxy presets for Twitch live HLS resolution.
///
/// Fork user decision (2026-12-22, Round 2 — superseding the earlier official-
/// embed default): this single registry file is the ONLY location under
/// `lib/src/media/video/twitch/` permitted to hold built-in third-party proxy
/// hostnames (enforced by `twitch_gate_test.dart` and
/// `twitch_settings_schema_test.dart`).
///
/// Security & privacy invariants:
/// * Live playback defaults to Fushi's libmpv player via Automatic proxy
///   selection, falling back to Twitch's official embedded player only if every
///   proxy fails. Users may switch to Official at any time to contact no proxy.
/// * Resolution stays inside the Rust `CustomEndpointResolver`
///   (`native/fushi_twitch/src/resolver.rs`), which expands each bare HTTPS
///   base URL to
///   `{base}/live/{channel}?allow_source=true&allow_audio_only=true&fast_bread=true`
///   and sends **only** the channel name — never Twitch OAuth tokens, cookies,
///   or user identifiers.
/// * ReYohoho (`proxy4.rhhhhhhh.live`) from PurpleTV's `ProxyImpl` enum is
///   intentionally omitted: static analysis of `Proxy.maybeHookStreamManifestResponse`
///   and `ProxyHook.maybeAddInterceptor` in `classes14.dex` shows it works as an
///   OkHttp network interceptor on the native Twitch app's requests rather than
///   a standalone `/live/{channel}` HLS playlist proxy.
///
/// Pure Dart: no Flutter, no storage, no network, no native library.
library;

import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';

/// Provider grouping for built-in third-party proxy presets.
enum TwitchProxyProvider {
  luminous('Luminous'),
  perfProd('PerfProd');

  const TwitchProxyProvider(this.label);

  final String label;
}

/// One opt-in third-party HLS proxy preset.
final class TwitchProxyPreset {
  const TwitchProxyPreset({
    required this.id,
    required this.provider,
    required this.region,
    required this.baseUrl,
  });

  /// Stable identifier valid for `CustomEndpointResolver` (`[A-Za-z0-9_.-]+`).
  final String id;

  /// Provider group shown in Twitch settings.
  final TwitchProxyProvider provider;

  /// Region label shown on the picker chip (e.g. `EU (RU)`).
  final String region;

  /// Bare HTTPS base URL expanded by Rust `CustomEndpointResolver`.
  final String baseUrl;

  /// Combined display name (e.g. `Luminous · EU (RU)`).
  String get label => '${provider.label} · $region';

  /// Converts this preset into an endpoint profile for the native core.
  ///
  /// Carries no custom headers, cookies, or credentials.
  TwitchEndpointProfile toEndpointProfile({
    int priority = kTwitchEndpointDefaultPriority,
    int connectTimeoutMs = kTwitchEndpointDefaultTimeoutMs,
  }) => TwitchEndpointProfile(
    id: id,
    url: baseUrl,
    name: label,
    priority: priority,
    enabled: true,
    connectTimeoutMs: connectTimeoutMs,
  );
}

/// Short per-proxy timeout used during automatic proxy failover so unreachable
/// nodes fail over quickly before libmpv starts.
const int kTwitchAutoProxyTimeoutMs = 3500;

/// Sentinel stored when no specific proxy preset is pinned (automatic order).
const String kTwitchProxyPresetAutoId = '';

/// Default preset fallback when a non-empty preset identifier is required.
const String kDefaultTwitchProxyPresetId = 'preset.luminous_eu';

/// Built-in opt-in third-party proxy presets mirroring PurpleTV's public
/// playlist proxies (`Luminous` and `PerfProd`).
const List<TwitchProxyPreset> kTwitchProxyPresets = <TwitchProxyPreset>[
  // Luminous
  TwitchProxyPreset(
    id: 'preset.luminous_eu',
    provider: TwitchProxyProvider.luminous,
    region: 'EU (RU)',
    baseUrl: 'https://eu.luminous.dev',
  ),
  TwitchProxyPreset(
    id: 'preset.luminous_eu2',
    provider: TwitchProxyProvider.luminous,
    region: 'EU2 (UA)',
    baseUrl: 'https://eu2.luminous.dev',
  ),
  TwitchProxyPreset(
    id: 'preset.luminous_eu3',
    provider: TwitchProxyProvider.luminous,
    region: 'EU3 (BG)',
    baseUrl: 'https://eu3.luminous.dev',
  ),
  TwitchProxyPreset(
    id: 'preset.luminous_as',
    provider: TwitchProxyProvider.luminous,
    region: 'AS (KZ)',
    baseUrl: 'https://as.luminous.dev',
  ),
  // PerfProd
  TwitchProxyPreset(
    id: 'preset.pp_eu',
    provider: TwitchProxyProvider.perfProd,
    region: 'EU',
    baseUrl: 'https://lb-eu.cdn-perfprod.com',
  ),
  TwitchProxyPreset(
    id: 'preset.pp_eu2',
    provider: TwitchProxyProvider.perfProd,
    region: 'EU2',
    baseUrl: 'https://lb-eu2.cdn-perfprod.com',
  ),
  TwitchProxyPreset(
    id: 'preset.pp_eu3',
    provider: TwitchProxyProvider.perfProd,
    region: 'EU3 (RU)',
    baseUrl: 'https://lb-eu3.cdn-perfprod.com',
  ),
  TwitchProxyPreset(
    id: 'preset.pp_eu4',
    provider: TwitchProxyProvider.perfProd,
    region: 'EU4',
    baseUrl: 'https://lb-eu4.cdn-perfprod.com',
  ),
  TwitchProxyPreset(
    id: 'preset.pp_eu5',
    provider: TwitchProxyProvider.perfProd,
    region: 'EU5',
    baseUrl: 'https://lb-eu5.cdn-perfprod.com',
  ),
  TwitchProxyPreset(
    id: 'preset.pp_na',
    provider: TwitchProxyProvider.perfProd,
    region: 'NA',
    baseUrl: 'https://lb-na.cdn-perfprod.com',
  ),
  TwitchProxyPreset(
    id: 'preset.pp_sa',
    provider: TwitchProxyProvider.perfProd,
    region: 'SA',
    baseUrl: 'https://lb-sa.cdn-perfprod.com',
  ),
  TwitchProxyPreset(
    id: 'preset.pp_as',
    provider: TwitchProxyProvider.perfProd,
    region: 'AS',
    baseUrl: 'https://lb-as.cdn-perfprod.com',
  ),
];

/// Returns the preset matching [id], or null when unknown.
TwitchProxyPreset? twitchProxyPresetById(String? id) {
  if (id == null || id.isEmpty) return null;
  for (final TwitchProxyPreset preset in kTwitchProxyPresets) {
    if (preset.id == id) return preset;
  }
  return null;
}

/// Returns [id] when it matches a built-in preset, else
/// [kDefaultTwitchProxyPresetId].
String sanitizeTwitchProxyPresetId(String? id) =>
    twitchProxyPresetById(id)?.id ?? kDefaultTwitchProxyPresetId;

/// Returns [id] when it matches a built-in preset, else empty string
/// ([kTwitchProxyPresetAutoId]) for automatic preset ordering.
String sanitizeOptionalTwitchProxyPresetId(String? id) =>
    twitchProxyPresetById(id)?.id ?? kTwitchProxyPresetAutoId;

/// Default automatic failover order: globally reachable Luminous nodes first,
/// followed by regional PerfProd nodes (SA/NA/EU/AS).
const List<String> _kAutomaticProxyOrder = <String>[
  'preset.luminous_eu',
  'preset.luminous_eu2',
  'preset.luminous_as',
  'preset.luminous_eu3',
  'preset.pp_sa',
  'preset.pp_na',
  'preset.pp_eu',
  'preset.pp_eu2',
  'preset.pp_eu3',
  'preset.pp_eu4',
  'preset.pp_eu5',
  'preset.pp_as',
];

/// Builds priority-ordered endpoint profiles for Automatic proxy failover:
/// [preferredPresetId] first (if chosen), then [lastWorkingPresetId] (if
/// remembered), then the remaining built-in presets in fast-failover order.
List<TwitchEndpointProfile> twitchOrderedProxyProfiles({
  String? preferredPresetId,
  String? lastWorkingPresetId,
  int connectTimeoutMs = kTwitchAutoProxyTimeoutMs,
}) {
  final List<TwitchProxyPreset> ordered = <TwitchProxyPreset>[];
  final Set<String> seen = <String>{};
  void addById(String? id) {
    final TwitchProxyPreset? preset = twitchProxyPresetById(id);
    if (preset != null && seen.add(preset.id)) {
      ordered.add(preset);
    }
  }

  addById(preferredPresetId);
  addById(lastWorkingPresetId);
  for (final String id in _kAutomaticProxyOrder) {
    addById(id);
  }
  for (final TwitchProxyPreset preset in kTwitchProxyPresets) {
    if (seen.add(preset.id)) ordered.add(preset);
  }
  return List<TwitchEndpointProfile>.unmodifiable(<TwitchEndpointProfile>[
    for (int i = 0; i < ordered.length; i++)
      ordered[i].toEndpointProfile(
        priority: i,
        connectTimeoutMs: connectTimeoutMs,
      ),
  ]);
}

/// Returns all built-in presets for [provider] in display order.
List<TwitchProxyPreset> twitchProxyPresetsFor(TwitchProxyProvider provider) =>
    List<TwitchProxyPreset>.unmodifiable(<TwitchProxyPreset>[
      for (final TwitchProxyPreset preset in kTwitchProxyPresets)
        if (preset.provider == provider) preset,
    ]);

final RegExp _twitchChannelLoginPattern = RegExp(r'^[a-z0-9_]{1,25}$');

/// Bare-base query parameters appended by Rust
/// `CustomEndpointResolver::expand_endpoint_url`.
const String kTwitchProxyBareBaseQuery =
    'allow_source=true&allow_audio_only=true&fast_bread=true';

/// Pure preview of the exact URL Rust `CustomEndpointResolver` requests for
/// [preset] and [channel] (returns null if [channel] is not a valid Twitch
/// login). Dart never sends HTTP requests to presets directly.
String? twitchProxyPresetRequestUrl(TwitchProxyPreset preset, String channel) {
  final String clean = channel.trim().toLowerCase();
  if (!_twitchChannelLoginPattern.hasMatch(clean)) return null;
  final String base = preset.baseUrl.endsWith('/')
      ? preset.baseUrl.substring(0, preset.baseUrl.length - 1)
      : preset.baseUrl;
  return '$base/live/$clean?$kTwitchProxyBareBaseQuery';
}
