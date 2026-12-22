/// The Twitch account: who is signed in and the sign-in itself.
///
/// The sign-in is Twitch's device-code flow, the one Twitch accepts for an app
/// without a web server: one tap asks for a code and opens Twitch with that
/// code already filled in, the user taps Authorize, and the controller notices
/// on its own. The code stays on screen for confirming on another device.
/// (A browser redirect back to `fushi://` cannot be registered: Twitch only
/// accepts HTTPS redirect addresses.)
///
/// [compact] drops the section title and the status line, for the Twitch tab,
/// which has a title of its own. Nothing starts by itself: the worker is created
/// by the buttons here, and the hub decides whether that is allowed (gate,
/// switch, Client ID). Only short codes are shown for failures, never a token,
/// a response or an address.
///
/// The stored sign-in is read by the worker as it starts, so until a worker is
/// ready the session is not known ([TwitchSessionState.unknown]): the section
/// then says so ("Checking your Twitch account…", "Not checked yet") and offers
/// to check, but never says "not signed in" and never offers the sign-in, which
/// belongs to a session known to be signed out.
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
  const TwitchAccountSection({
    required this.hub,
    this.compact = false,
    this.openExternal,
    super.key,
  });

  final TwitchSessionHub hub;
  final bool compact;

  /// Opens a sign-in address outside Fushi; null uses the system browser or
  /// the Twitch app. Replaceable in tests.
  final Future<bool> Function(Uri uri)? openExternal;

  @override
  State<TwitchAccountSection> createState() => _TwitchAccountSectionState();
}

class _TwitchAccountSectionState extends State<TwitchAccountSection>
    with TwitchActionRunner<TwitchAccountSection> {
  /// Set by a tap on "Sign in": the next code is opened on Twitch once.
  bool _openNextCode = false;

  TwitchSessionHub get _hub => widget.hub;

  /// Starts the worker so the stored sign-in is read (nothing else).
  Future<void> _check() => runAction(() async {
    await _hub.ensureReady();
  });

  /// Starts the worker if needed, then the device-code sign-in unless the
  /// stored session turned out to be valid.
  Future<void> _signIn() => runAction(() async {
    await _hub.ensureReady();
    if (_hub.sessionState == TwitchSessionState.signedIn) return;
    _openNextCode = true;
    _hub.startDeviceLogin();
  });

  Future<bool> _launch(String raw) async {
    if (!isOpenableTwitchSignInAddress(raw)) return false;
    final Uri uri = Uri.parse(raw.trim());
    try {
      final Future<bool> Function(Uri uri)? open = widget.openExternal;
      if (open != null) return await open(uri);
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } on Object {
      return false;
    }
  }

  /// Opens Twitch once for the code the last tap on "Sign in" asked for.
  void _openCodeOnce(TwitchDeviceLogin? login) {
    final DeviceAuthChallenge? challenge = login?.challenge;
    if (!_openNextCode ||
        login == null ||
        login.state != TwitchDeviceLoginState.waiting ||
        challenge == null) {
      return;
    }
    _openNextCode = false;
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      if (mounted) unawaited(_openPage(challenge.verificationUri));
    });
  }

  Future<void> _openPage(String raw) async {
    if (await _launch(raw)) return;
    if (mounted) setState(() => errorText = TwitchText.signInOpenFailed);
  }

  Future<void> _copyCode(String code) async {
    await Clipboard.setData(ClipboardData(text: code));
    if (mounted) setState(() => infoText = TwitchText.signInCodeCopied);
  }

  /// What is known about the account, and no more: before a worker has
  /// answered the session is neither signed in nor signed out.
  String _headline(TwitchHubStatus status, TwitchSessionState session) =>
      switch (session) {
        TwitchSessionState.signedIn => TwitchText.signedInAs(_hub.auth.login),
        TwitchSessionState.signedOut => TwitchText.signedOut,
        TwitchSessionState.unknown => switch (status) {
          TwitchHubStatus.starting => TwitchText.accountChecking,
          TwitchHubStatus.idle => TwitchText.accountNotChecked,
          TwitchHubStatus.failed => TwitchText.statusFailed,
          TwitchHubStatus.crashed => TwitchText.statusCrashed,
          // Twitch is off or not set up: there is no worker to ask, and the
          // body says what is missing.
          _ => TwitchText.signedOut,
        },
      };

  @override
  Widget build(BuildContext context) {
    final TwitchHubStatus status = _hub.status;
    final TwitchSessionState session = _hub.sessionState;
    final bool signedIn = session == TwitchSessionState.signedIn;
    // The worker is starting: the stored session is being read right now.
    final bool checking =
        session == TwitchSessionState.unknown &&
        status == TwitchHubStatus.starting;
    final TwitchDeviceLogin? login = _hub.login;
    final bool signing = login != null && login.active;
    _openCodeOnce(login);
    final List<Widget> body = <Widget>[
      if (!widget.compact) ...<Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                _headline(status, session),
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            if (busy || checking)
              const Padding(
                padding: EdgeInsets.only(left: 8),
                child: TwitchSpinner(),
              ),
          ],
        ),
        if (!checking) const SizedBox(height: 12),
      ],
      if (!_hub.canStart)
        const TwitchHint(TwitchText.accountNeedsSetup, bottom: 0)
      else if (signedIn)
        Align(
          alignment: Alignment.centerLeft,
          child: FushiOutlinedButton.icon(
            onPressed: busy ? null : () => unawaited(runAction(_hub.signOut)),
            icon: const FushiIcon(FushiIcons.logout),
            label: const Text(TwitchText.signOut),
          ),
        )
      else if (checking)
        ..._checkingChildren()
      else if (session == TwitchSessionState.signedOut)
        ..._signedOutChildren(context, login, signing)
      else
        ..._unknownChildren(),
    ];
    return Column(
      key: const ValueKey<String>('twitch-account'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (!widget.compact) const FushiSectionTitle(TwitchText.accountSection),
        actionNotice(),
        TwitchGroup(children: body),
      ],
    );
  }

  /// The stored sign-in is being read. The full section says so in its
  /// headline; the compact one has no headline, so it carries the line itself.
  List<Widget> _checkingChildren() => <Widget>[
    if (widget.compact)
      const Row(
        children: <Widget>[
          TwitchSpinner(),
          SizedBox(width: 12),
          Expanded(child: Text(TwitchText.accountChecking)),
        ],
      ),
  ];

  /// The session is not known (no worker started yet, or it could not start):
  /// the one thing to offer is asking for it. Signing in waits for the answer.
  List<Widget> _unknownChildren() => <Widget>[
    Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        FushiFilledButton.icon(
          onPressed: busy ? null : () => unawaited(_check()),
          icon: const FushiIcon(FushiIcons.refresh),
          label: const Text(TwitchText.accountCheck),
        ),
        if (busy) const TwitchSpinner(),
      ],
    ),
  ];

  /// A ready worker holds no session: the device-code sign-in.
  List<Widget> _signedOutChildren(
    BuildContext context,
    TwitchDeviceLogin? login,
    bool signing,
  ) {
    return <Widget>[
      if (login != null &&
          login.state != TwitchDeviceLoginState.idle &&
          login.state != TwitchDeviceLoginState.cancelled) ...<Widget>[
        _loginPanel(context, login),
        const SizedBox(height: 12),
      ],
      if (!signing) ...<Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            FushiFilledButton.icon(
              onPressed: busy ? null : () => unawaited(_signIn()),
              icon: const FushiIcon(FushiIcons.login),
              label: const Text(TwitchText.signIn),
            ),
            if (busy) const TwitchSpinner(),
          ],
        ),
        const SizedBox(height: 12),
        const TwitchHint(TwitchText.signInHelp, bottom: 0),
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
      TwitchDeviceLoginState.cancelled => const SizedBox.shrink(),
    };
  }

  /// The sign-in button below the notice starts a new attempt.
  Widget _retryNotice(String message, FushiNoticeSeverity severity) =>
      FushiInlineNotice(severity: severity, message: message);

  Widget _codePanel(BuildContext context, TwitchDeviceLogin login) {
    final DeviceAuthChallenge? challenge = login.challenge;
    if (challenge == null) return const SizedBox.shrink();
    final ThemeData theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const Row(
          children: <Widget>[
            TwitchSpinner(),
            SizedBox(width: 12),
            Expanded(child: Text(TwitchText.signInWaiting)),
          ],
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
            FushiTextButton(
              onPressed: login.cancel,
              child: const Text(TwitchText.signInCancel),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Text(TwitchText.signInOtherDevice, style: theme.textTheme.bodySmall),
        const SizedBox(height: 4),
        Row(
          children: <Widget>[
            Expanded(
              child: SelectableText(
                challenge.userCode,
                key: const ValueKey<String>('twitch-device-code'),
                style: theme.textTheme.headlineSmall?.copyWith(
                  letterSpacing: 4,
                ),
              ),
            ),
            FushiTextButton(
              onPressed: () => unawaited(_copyCode(challenge.userCode)),
              child: const Text(TwitchText.signInCopyCode),
            ),
          ],
        ),
      ],
    );
  }
}
