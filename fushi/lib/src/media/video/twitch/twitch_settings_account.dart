/// The Twitch account section of the settings: who is signed in, the device-code
/// sign-in (a short code confirmed on any device, no redirect address needed)
/// and, as an advanced option, the browser sign-in through `fushi://auth/twitch`.
///
/// Nothing starts by itself. The worker is created by the explicit buttons here
/// ("Check", "Sign in"); the hub decides whether that is allowed (gate, switch,
/// Client ID). Only short codes are shown for failures, never a token, a
/// response or an address.
library;

import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:fushi/src/media/video/twitch/twitch_device_login.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_common.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/utils/components/fushi_inline_notice.dart';
import 'package:fushi/src/utils/components/fushi_section_title.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi_twitch/fushi_twitch.dart' show DeviceAuthChallenge;
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

/// Whether [raw] is an address that may be opened for a sign-in: plain HTTPS
/// with a host and no credentials.
bool isOpenableTwitchSignInAddress(String raw) {
  final Uri? uri = Uri.tryParse(raw.trim());
  return uri != null &&
      uri.scheme == 'https' &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty;
}

class TwitchAccountSection extends StatefulWidget {
  const TwitchAccountSection({required this.hub, super.key});

  final TwitchSessionHub hub;

  @override
  State<TwitchAccountSection> createState() => _TwitchAccountSectionState();
}

class _TwitchAccountSectionState extends State<TwitchAccountSection>
    with TwitchActionRunner<TwitchAccountSection> {
  bool _advanced = false;

  TwitchSessionHub get _hub => widget.hub;

  /// Starts the worker so the stored sign-in is read (nothing else).
  Future<void> _check() => runAction(() async {
    await _hub.ensureReady();
  });

  /// Starts the worker if needed, then the device-code sign-in unless the
  /// stored session turned out to be valid.
  Future<void> _signIn() => runAction(() async {
    await _hub.ensureReady();
    if (_hub.signedIn) return;
    _hub.startDeviceLogin();
  });

  Future<bool> _launch(String raw) async {
    if (!isOpenableTwitchSignInAddress(raw)) return false;
    try {
      return await launchUrl(
        Uri.parse(raw.trim()),
        mode: LaunchMode.externalApplication,
      );
    } on Object {
      return false;
    }
  }

  Future<void> _openPage(String raw) async {
    if (await _launch(raw)) return;
    if (mounted) setState(() => errorText = TwitchText.signInOpenFailed);
  }

  Future<void> _copyCode(String code) async {
    await Clipboard.setData(ClipboardData(text: code));
    if (mounted) setState(() => infoText = TwitchText.signInCodeCopied);
  }

  /// Opens Twitch's authorization page in the system browser; the answer comes
  /// back as `fushi://auth/twitch` and is completed by the app's link handler.
  Future<void> _browserSignIn() => runAction(() async {
    final String address = await _hub.beginPkceLogin();
    if (!mounted) return;
    if (await _launch(address)) {
      if (mounted) setState(() => infoText = TwitchText.browserSignInOpened);
    } else if (mounted) {
      setState(() => errorText = TwitchText.signInOpenFailed);
    }
  });

  String _headline(TwitchHubStatus status, bool signedIn) => switch (status) {
    TwitchHubStatus.ready =>
      signedIn ? TwitchText.signedInAs(_hub.auth.login) : TwitchText.signedOut,
    TwitchHubStatus.starting => TwitchText.statusStarting,
    TwitchHubStatus.failed => TwitchText.statusFailed,
    TwitchHubStatus.crashed => TwitchText.statusCrashed,
    TwitchHubStatus.idle => TwitchText.accountNotChecked,
    _ => TwitchText.signedOut,
  };

  @override
  Widget build(BuildContext context) {
    final TwitchHubStatus status = _hub.status;
    final bool signedIn = _hub.signedIn && status == TwitchHubStatus.ready;
    final TwitchDeviceLogin? login = _hub.login;
    final bool signing = login != null && login.active;
    return Column(
      key: const ValueKey<String>('twitch-account'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const FushiSectionTitle(TwitchText.accountSection),
        actionNotice(),
        TwitchGroup(
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    _headline(status, signedIn),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                if (busy || status == TwitchHubStatus.starting)
                  const Padding(
                    padding: EdgeInsets.only(left: 8),
                    child: TwitchSpinner(),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            if (!_hub.canStart)
              const TwitchHint(TwitchText.accountNeedsSetup, bottom: 0)
            else if (signedIn)
              Align(
                alignment: Alignment.centerLeft,
                child: FushiOutlinedButton.icon(
                  onPressed: busy
                      ? null
                      : () => unawaited(runAction(_hub.signOut)),
                  icon: const FushiIcon(FushiIcons.logout),
                  label: const Text(TwitchText.signOut),
                ),
              )
            else
              ..._signedOutChildren(context, status, login, signing),
          ],
        ),
      ],
    );
  }

  List<Widget> _signedOutChildren(
    BuildContext context,
    TwitchHubStatus status,
    TwitchDeviceLogin? login,
    bool signing,
  ) {
    final bool starting = status == TwitchHubStatus.starting;
    return <Widget>[
      if (login != null &&
          login.state != TwitchDeviceLoginState.idle) ...<Widget>[
        _loginPanel(context, login),
        const SizedBox(height: 12),
      ],
      if (!signing)
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            FushiFilledButton.icon(
              onPressed: busy || starting ? null : () => unawaited(_signIn()),
              icon: const FushiIcon(FushiIcons.login),
              label: const Text(TwitchText.signIn),
            ),
            if (status != TwitchHubStatus.ready)
              FushiOutlinedButton.icon(
                onPressed: busy || starting ? null : () => unawaited(_check()),
                icon: const FushiIcon(FushiIcons.refresh),
                label: const Text(TwitchText.accountCheck),
              ),
          ],
        ),
      const SizedBox(height: 12),
      const TwitchHint(TwitchText.signInHelp, bottom: 0),
      if (!signing) ..._advancedChildren(context, status),
    ];
  }

  List<Widget> _advancedChildren(BuildContext context, TwitchHubStatus status) {
    return <Widget>[
      Align(
        alignment: Alignment.centerLeft,
        child: FushiTextButton(
          onPressed: () => setState(() => _advanced = !_advanced),
          child: Text(
            _advanced ? TwitchText.advancedHide : TwitchText.advancedShow,
          ),
        ),
      ),
      if (_advanced) ...<Widget>[
        const TwitchHint(TwitchText.signInBrowserHint),
        Text(
          TwitchText.redirectAddress,
          style: Theme.of(context).textTheme.labelLarge,
        ),
        const SizedBox(height: 4),
        const SelectableText(kTwitchRedirectUri),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: FushiOutlinedButton.icon(
            onPressed: busy || status == TwitchHubStatus.starting
                ? null
                : () => unawaited(_browserSignIn()),
            icon: const FushiIcon(FushiIcons.openInNew),
            label: const Text(TwitchText.signInBrowser),
          ),
        ),
      ],
    ];
  }

  /// What the running or finished device-code sign-in shows.
  Widget _loginPanel(BuildContext context, TwitchDeviceLogin login) {
    return switch (login.state) {
      TwitchDeviceLoginState.idle => const SizedBox.shrink(),
      TwitchDeviceLoginState.starting => const Row(
        children: <Widget>[
          TwitchSpinner(),
          SizedBox(width: 12),
          Expanded(child: Text(TwitchText.signInStarting)),
        ],
      ),
      TwitchDeviceLoginState.waiting => _codePanel(context, login),
      TwitchDeviceLoginState.authorized => const TwitchHint(
        TwitchText.signInSucceeded,
        bottom: 0,
      ),
      TwitchDeviceLoginState.denied => _retryNotice(
        TwitchText.signInDenied,
        FushiNoticeSeverity.error,
      ),
      TwitchDeviceLoginState.expired => _retryNotice(
        TwitchText.signInExpired,
        FushiNoticeSeverity.warning,
      ),
      TwitchDeviceLoginState.failed => _retryNotice(
        TwitchText.errorFor(login.errorCode ?? TwitchText.unexpected),
        FushiNoticeSeverity.error,
      ),
      TwitchDeviceLoginState.cancelled => const TwitchHint(
        TwitchText.signInCancelled,
        bottom: 0,
      ),
    };
  }

  Widget _retryNotice(String message, FushiNoticeSeverity severity) {
    return FushiInlineNotice(
      severity: severity,
      message: message,
      actions: <Widget>[
        FushiTextButton(
          onPressed: busy ? null : () => unawaited(_signIn()),
          child: const Text(TwitchText.signInTryAgain),
        ),
      ],
    );
  }

  Widget _codePanel(BuildContext context, TwitchDeviceLogin login) {
    final DeviceAuthChallenge? challenge = login.challenge;
    if (challenge == null) return const SizedBox.shrink();
    final ThemeData theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(TwitchText.signInCodeLabel, style: theme.textTheme.labelLarge),
        const SizedBox(height: 4),
        SelectableText(
          challenge.userCode,
          key: const ValueKey<String>('twitch-device-code'),
          style: theme.textTheme.headlineMedium?.copyWith(letterSpacing: 4),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            FushiFilledButton.icon(
              onPressed: () => unawaited(_openPage(challenge.verificationUri)),
              icon: const FushiIcon(FushiIcons.openInNew),
              label: const Text(TwitchText.signInOpenPage),
            ),
            FushiOutlinedButton.icon(
              onPressed: () => unawaited(_copyCode(challenge.userCode)),
              icon: const FushiIcon(FushiIcons.copy),
              label: const Text(TwitchText.signInCopyCode),
            ),
            FushiTextButton(
              onPressed: login.cancel,
              child: const Text(TwitchText.signInCancel),
            ),
          ],
        ),
        const SizedBox(height: 12),
        const Row(
          children: <Widget>[
            TwitchSpinner(),
            SizedBox(width: 12),
            Expanded(child: Text(TwitchText.signInWaiting)),
          ],
        ),
      ],
    );
  }
}
