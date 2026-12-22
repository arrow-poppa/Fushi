/// What the Twitch tab shows before the catalog: the sign-in itself, not a
/// pointer to the settings.
///
/// A person who opens the tab wants to use their Twitch account, so the
/// device-code sign-in ([TwitchAccountSection]) is placed right here. Only the
/// states where that cannot work say why and offer a way forward: Twitch turned
/// off (one tap turns it on) and a build without a Twitch application (Twitch
/// signs accounts in only through a registered application, so the panel
/// offers the official Twitch app or site, and the settings for a Client ID).
///
/// Like the settings sections it is built from the hub only and starts nothing
/// by itself; the hub keeps the gate, the switch and the Client ID rules.
///
/// The invitation to sign in is only for a session known to be signed out
/// ([TwitchSessionState.signedOut]). The stored sign-in is read by the worker as
/// it starts, so until a worker is ready the session is not known, and then the
/// panel says so (through the account section) instead of inviting a user who
/// may well be signed in already.
library;

import 'dart:async';

import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_account.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_common.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

/// The public Twitch home page, opened in the Twitch app when it is installed.
final Uri kTwitchHomeUri = Uri.parse('https://www.twitch.tv/');

/// Opens [uri] outside Fushi. Replaceable in tests.
typedef TwitchExternalOpener = Future<bool> Function(Uri uri);

Future<bool> _openExternally(Uri uri) async {
  try {
    return await launchUrl(uri, mode: LaunchMode.externalApplication);
  } on Object {
    return false;
  }
}

class TwitchSignInPanel extends StatefulWidget {
  const TwitchSignInPanel({
    required this.hub,
    required this.onOpenSettings,
    this.openExternal = _openExternally,
    super.key,
  });

  final TwitchSessionHub hub;
  final VoidCallback onOpenSettings;
  final TwitchExternalOpener openExternal;

  @override
  State<TwitchSignInPanel> createState() => _TwitchSignInPanelState();
}

class _TwitchSignInPanelState extends State<TwitchSignInPanel>
    with TwitchActionRunner<TwitchSignInPanel> {
  TwitchSessionHub get _hub => widget.hub;

  Future<void> _turnOn() => runAction(() => _hub.setActive(true));

  Future<void> _openTwitch() async {
    final bool opened = await widget.openExternal(kTwitchHomeUri);
    if (!mounted) return;
    setState(() => errorText = opened ? null : TwitchText.signInOpenFailed);
  }

  Widget _settingsButton() => FushiTextButton(
    onPressed: widget.onOpenSettings,
    child: const Text(TwitchText.feedSettings),
  );

  @override
  Widget build(BuildContext context) {
    final TwitchHubStatus status = _hub.status;
    final TextTheme text = Theme.of(context).textTheme;
    return Column(
      key: const ValueKey<String>('twitch-sign-in-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        actionNotice(),
        ...switch (status) {
          TwitchHubStatus.unavailable => <Widget>[
            const TwitchHint(TwitchText.statusUnavailable, bottom: 0),
          ],
          TwitchHubStatus.disabled => <Widget>[
            Text(TwitchText.feedTurnedOff, style: text.bodyLarge),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                FushiFilledButton(
                  onPressed: busy ? null : () => unawaited(_turnOn()),
                  child: const Text(TwitchText.feedTurnOn),
                ),
                _settingsButton(),
              ],
            ),
          ],
          TwitchHubStatus.needsClientId => <Widget>[
            Text(TwitchText.feedNoAppTitle, style: text.titleMedium),
            const SizedBox(height: 8),
            const TwitchHint(TwitchText.feedNoAppBody),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                FushiFilledButton.icon(
                  onPressed: busy ? null : () => unawaited(_openTwitch()),
                  icon: const FushiIcon(FushiIcons.openInNew),
                  label: const Text(TwitchText.feedOpenTwitch),
                ),
                _settingsButton(),
              ],
            ),
          ],
          _ => <Widget>[
            if (_hub.sessionState == TwitchSessionState.signedOut) ...<Widget>[
              Text(TwitchText.feedSignInTitle, style: text.titleLarge),
              const SizedBox(height: 8),
              const TwitchHint(TwitchText.feedSignInIntro),
            ],
            TwitchAccountSection(
              hub: _hub,
              compact: true,
              openExternal: widget.openExternal,
            ),
            const SizedBox(height: 8),
            Align(alignment: Alignment.centerLeft, child: _settingsButton()),
          ],
        },
      ],
    );
  }
}
