/// The Client ID of the user's own Twitch application.
///
/// Fushi ships no Twitch application, so nothing starts until the user pastes
/// theirs. A Client ID is public by design (unlike a client secret, which Fushi
/// never asks for), but it is still shown shortened: the field is for entering
/// it, not for reading it back. A different ID is a different application, so
/// changing or removing it signs the user out (the hub does that).
library;

import 'dart:async';

import 'package:fushi/src/media/video/twitch/twitch_prefs.dart'
    show isValidTwitchClientId;
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_common.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_section_title.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:material_ui/material_ui.dart';

/// [id] shortened for display: `abcd…wxyz`, or less for a short value.
String twitchMaskClientId(String id) {
  final String value = id.trim();
  if (value.isEmpty) return '';
  if (value.length < 12) return '${value.substring(0, 2)}…';
  return '${value.substring(0, 4)}…${value.substring(value.length - 4)}';
}

class TwitchClientIdSection extends StatefulWidget {
  const TwitchClientIdSection({required this.hub, super.key});

  final TwitchSessionHub hub;

  @override
  State<TwitchClientIdSection> createState() => _TwitchClientIdSectionState();
}

class _TwitchClientIdSectionState extends State<TwitchClientIdSection>
    with TwitchActionRunner<TwitchClientIdSection> {
  final TextEditingController _controller = TextEditingController();
  String? _invalid;

  TwitchSessionHub get _hub => widget.hub;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() => runAction(() async {
    final String value = _controller.text.trim();
    if (!isValidTwitchClientId(value) || !await _hub.setClientId(value)) {
      if (mounted) setState(() => _invalid = TwitchText.clientIdInvalid);
      return;
    }
    if (!mounted) return;
    _controller.clear();
    setState(() {
      _invalid = null;
      infoText = TwitchText.clientIdSaved;
    });
  });

  Future<void> _remove() => runAction(() async {
    await _hub.setClientId('');
    if (mounted) setState(() => _invalid = null);
  }, done: TwitchText.clientIdRemoved);

  @override
  Widget build(BuildContext context) {
    final String saved = _hub.prefs?.clientId ?? '';
    final bool canSave = !busy && _controller.text.trim().isNotEmpty;
    return Column(
      key: const ValueKey<String>('twitch-client-id'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const FushiSectionTitle(TwitchText.clientIdSection),
        const TwitchHint(TwitchText.clientIdHelp),
        actionNotice(),
        TwitchGroup(
          children: <Widget>[
            Text(
              saved.isEmpty
                  ? TwitchText.clientIdNone
                  : TwitchText.clientIdStored(twitchMaskClientId(saved)),
              key: const ValueKey<String>('twitch-client-id-state'),
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 12),
            FushiTextField(
              controller: _controller,
              labelText: TwitchText.clientIdLabel,
              hintText: saved.isEmpty ? null : TwitchText.clientIdReplace,
              errorText: _invalid,
              enabled: !busy,
              autocorrect: false,
              textInputAction: TextInputAction.done,
              onChanged: (String _) => setState(() => _invalid = null),
              onSubmitted: (String _) {
                if (canSave) unawaited(_save());
              },
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                FushiFilledButton(
                  onPressed: canSave ? () => unawaited(_save()) : null,
                  child: const Text(TwitchText.clientIdSave),
                ),
                if (saved.isNotEmpty)
                  FushiOutlinedButton(
                    destructive: true,
                    onPressed: busy ? null : () => unawaited(_remove()),
                    child: const Text(TwitchText.clientIdRemove),
                  ),
              ],
            ),
            if (saved.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              const TwitchHint(TwitchText.clientIdChangeNote, bottom: 0),
            ],
          ],
        ),
      ],
    );
  }
}
