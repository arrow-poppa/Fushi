/// App implementation of the `fushi_twitch` credential vault on top of the
/// system secure storage (Keychain / Keystore / libsecret / Windows DPAPI via
/// `flutter_secure_storage`), with the same options as the Stremio vault and
/// the music plugin vault key.
///
/// The package hands over one opaque JSON string (the access and refresh
/// token record the native core rotates); this class never parses or logs it.
/// A `null` write deletes the entry.
///
/// The twitch.tv web session the user may link for direct playback has its own
/// entry ([kTwitchWebSessionVaultKey]). The entry existing is the setting being
/// on, so there is no preference for it.
///
/// A second, separate entry ([kTwitchEndpointsVaultKey]) holds the user's live
/// resolver endpoint profiles: their URLs may embed a private key, so they
/// never go to the preferences table, a backup or a log. The credential entry
/// ([kTwitchVaultKey]) is written by the native client only.
library;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

/// Storage entry of the Twitch credential record. Versioned so a future format
/// change can migrate.
const String kTwitchVaultKey = 'fushi.twitch.vault.v1';

/// Storage entry of the user's endpoint profiles (secure, device-local).
const String kTwitchEndpointsVaultKey = 'fushi.twitch.endpoints.v1';

/// Storage entry of the linked twitch.tv web session, when the user chose it.
const String kTwitchWebSessionVaultKey = 'fushi.twitch.web_session.v1';

final class FlutterSecureTwitchVault implements TwitchVault {
  FlutterSecureTwitchVault({
    String key = kTwitchVaultKey,
    FlutterSecureStorage? storage,
  }) : _key = key,
       _storage = storage ?? _defaultStorage;

  static const FlutterSecureStorage _defaultStorage = FlutterSecureStorage(
    // Never auto-wipe on a read error: a silent wipe would sign the user out of
    // Twitch (or drop their endpoint profiles) without explanation. Fail the
    // operation instead.
    aOptions: AndroidOptions(resetOnError: false),
    // Device-local: the keychain item does not migrate through iCloud or
    // backups to another device.
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
    // Legacy login keychain: the data-protection keychain needs entitlements
    // that Developer ID side-loaded builds do not have (docs/agent/apple-signing.md).
    mOptions: MacOsOptions(
      usesDataProtectionKeychain: false,
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );

  final String _key;
  final FlutterSecureStorage _storage;

  @override
  Future<String?> read() => _storage.read(key: _key);

  @override
  Future<void> write(String? value) => value == null
      ? _storage.delete(key: _key)
      : _storage.write(key: _key, value: value);
}
