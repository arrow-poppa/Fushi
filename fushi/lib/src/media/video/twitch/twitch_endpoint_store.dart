/// The user's endpoint profiles in memory, backed by the secure storage.
///
/// A profile address may embed a private key, so the list lives in the system
/// secure storage (device-local, never in the preferences table, a backup or a
/// log) under its own entry, separate from the credential record the native
/// client owns.
///
/// Unlike a preference, a failed write is **reported**: the caller shows it,
/// and the in-memory list only changes once the write went through. Writes are
/// serialized, so the stored list is always the last one saved.
library;

import 'package:flutter/foundation.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart'
    show TwitchHubFailure;
import 'package:fushi_twitch/fushi_twitch.dart' show TwitchVault;

/// Why the store refused a change. It carries a short code only (never a
/// profile, an address or a header), which `describeTwitchError` turns into
/// text, so whatever the secure storage said stays out of the UI and the logs.
final class TwitchEndpointStoreException
    implements Exception, TwitchHubFailure {
  const TwitchEndpointStoreException(this.code);

  /// The secure storage could not be read or written.
  static const String storage = 'storage';

  /// The list would hold more than [kTwitchMaxEndpointProfiles] profiles.
  static const String tooManyProfiles = 'too_many_profiles';

  final String code;

  @override
  String get displayCode => code;

  @override
  String toString() => 'TwitchEndpointStoreException($code)';
}

class TwitchEndpointStore extends ChangeNotifier {
  TwitchEndpointStore({required TwitchVault vault}) : _vault = vault;

  final TwitchVault _vault;

  List<TwitchEndpointProfile> _profiles = const <TwitchEndpointProfile>[];
  bool _loaded = false;
  bool _loadFailed = false;
  Future<void>? _loading;
  Future<void> _tail = Future<void>.value();

  /// The stored profiles (unmodifiable). Empty until [load] finished.
  List<TwitchEndpointProfile> get profiles => _profiles;

  /// The profiles were read from the secure storage.
  bool get loaded => _loaded;

  /// The secure storage could not be read: the list stays empty and saving is
  /// refused, so an unreadable entry is never overwritten with an empty one.
  bool get loadFailed => _loadFailed;

  /// Reads the stored profiles once; concurrent callers share the read.
  Future<void> load() {
    if (_loaded) return Future<void>.value();
    final Future<void>? running = _loading;
    if (running != null) return running;
    final Future<void> started = _read().whenComplete(() => _loading = null);
    _loading = started;
    return started;
  }

  Future<void> _read() async {
    try {
      _profiles = decodeTwitchEndpointProfiles(await _vault.read());
      _loadFailed = false;
    } on Object {
      _profiles = const <TwitchEndpointProfile>[];
      _loadFailed = true;
    }
    _loaded = true;
    notifyListeners();
  }

  /// Replaces the stored list. Throws a [TwitchEndpointStoreException] when the
  /// secure storage refuses the write (the list is then unchanged) or when the
  /// list is not storable. An unread entry is read first, so it is never
  /// replaced by a list built without it.
  Future<void> save(List<TwitchEndpointProfile> next) {
    final Future<void> write = _tail.then((_) async {
      await load();
      if (_loadFailed) {
        throw const TwitchEndpointStoreException(
          TwitchEndpointStoreException.storage,
        );
      }
      final List<TwitchEndpointProfile> clean = <TwitchEndpointProfile>[
        for (final TwitchEndpointProfile profile in next)
          if (profile.id.isNotEmpty) profile,
      ];
      if (clean.length > kTwitchMaxEndpointProfiles) {
        throw const TwitchEndpointStoreException(
          TwitchEndpointStoreException.tooManyProfiles,
        );
      }
      try {
        await _vault.write(
          clean.isEmpty ? null : encodeTwitchEndpointProfiles(clean),
        );
      } on Object {
        // Whatever the storage said may mention the entry: drop it.
        throw const TwitchEndpointStoreException(
          TwitchEndpointStoreException.storage,
        );
      }
      _profiles = List<TwitchEndpointProfile>.unmodifiable(clean);
      notifyListeners();
    });
    // The next write must run whether or not this one failed.
    _tail = write.then((_) {}, onError: (Object _) {});
    return write;
  }

  /// Adds [profile], or replaces the one with the same id.
  Future<void> upsert(TwitchEndpointProfile profile) {
    if (!_loaded) return load().then((_) => upsert(profile));
    final List<TwitchEndpointProfile> next = <TwitchEndpointProfile>[
      for (final TwitchEndpointProfile existing in _profiles)
        existing.id == profile.id ? profile : existing,
    ];
    if (!next.any((TwitchEndpointProfile p) => p.id == profile.id)) {
      next.add(profile);
    }
    return save(next);
  }

  Future<void> remove(String id) {
    if (!_loaded) return load().then((_) => remove(id));
    return save(<TwitchEndpointProfile>[
      for (final TwitchEndpointProfile existing in _profiles)
        if (existing.id != id) existing,
    ]);
  }
}
