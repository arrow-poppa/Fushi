/// Availability gate for the Twitch integration.
///
/// Two conditions, both required, evaluated **before** anything Twitch is
/// created (no vault read, no native library load, no network):
///
/// 1. the build opted in with `--dart-define=FUSHI_TWITCH=true`
///    ([kTwitchBuildEnabled]); the feed, the settings and the sign-in do not
///    exist otherwise;
/// 2. [StoreRestrictedCapability.onlineVideoSource] is available. Twitch is a
///    third-party content source loaded at runtime, the same compliance class
///    as the Aniyomi extension host, so iOS never gets it.
///
/// The decision is written here once; consumers ask [isTwitchSourcesAvailable]
/// and never test the platform themselves (guard:
/// `test/build/ios_store_compliance_guard_test.dart`).
///
/// This gate only decides whether the Twitch front end exists. Playing
/// Twitch's own streams without a proxy is a separate, runtime opt-in of the
/// user (`TwitchPrefsStore.useInternalApi`, off by default); no build flag
/// enables it.
library;

import 'package:fushi/src/models/store_compliance.dart';

/// Compile-time opt-in. A `const` so a build without the define tree-shakes the
/// whole Twitch front end.
const bool kTwitchBuildEnabled = bool.fromEnvironment('FUSHI_TWITCH');

/// Pure form of the gate, for tests that must pin both platforms.
bool twitchAvailableOn({
  required bool buildEnabled,
  required bool onlineVideoSourceAvailable,
}) => buildEnabled && onlineVideoSourceAvailable;

/// Whether the Twitch front end may be shown and initialised on this build.
bool get isTwitchSourcesAvailable => twitchAvailableOn(
  buildEnabled: kTwitchBuildEnabled,
  onlineVideoSourceAvailable:
      StoreRestrictedCapability.onlineVideoSource.isAvailable,
);
