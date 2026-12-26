/// The video source settings for Twitch: Twitch itself in Fushi's player (the
/// default), a built-in proxy the user picks, the user's own HTTPS endpoints, or
/// Twitch's official embedded player. Choosing "Proxy" only opens the list:
/// nothing is saved, configured or contacted until a server is tapped.
///
/// Below it, off by default, is playing as the user: a twitch.tv web session
/// that direct playback uses (docs/agent/decision-board.md, Round 5). It is on
/// while one is linked, with no preference of its own. Nothing here reads or
/// shows it: what is known is whether there is one, and whose.
///
/// Design-system widgets only. Imports Twitch leaves and `src/utils` only.
library;

import 'dart:async';

import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_proxy_presets.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_common.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/media/video/twitch/twitch_web_sign_in.dart';
import 'package:fushi/src/media/video/twitch/twitch_web_sign_in_page.dart'
    show signInToTwitchWeb;
import 'package:fushi/src/utils/components/fushi_inline_notice.dart';
import 'package:fushi/src/utils/components/fushi_m3e_overlays.dart'
    show showFushiConfirmDialog;
import 'package:fushi/src/utils/components/fushi_section_title.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/components/settings_shared.dart'
    show AdaptiveSettingsSegmentedRow;
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi_twitch/fushi_twitch.dart' show TwitchWebSession;
import 'package:material_ui/material_ui.dart';

String _playbackSourceSubtitle(TwitchPlaybackSource source) => switch (source) {
  TwitchPlaybackSource.twitch => TwitchText.playbackSourceTwitchHint,
  TwitchPlaybackSource.proxy => TwitchText.playbackSourceProxyHint,
  TwitchPlaybackSource.customEndpoint => TwitchText.playbackSourceCustomHint,
  TwitchPlaybackSource.officialPlayer => TwitchText.playbackSourceOfficialHint,
};

String _playbackSourceLabel(TwitchPlaybackSource source) => switch (source) {
  TwitchPlaybackSource.twitch => TwitchText.playbackSourceTwitch,
  TwitchPlaybackSource.proxy => TwitchText.playbackSourceProxy,
  TwitchPlaybackSource.customEndpoint => TwitchText.playbackSourceCustom,
  TwitchPlaybackSource.officialPlayer => TwitchText.playbackSourceOfficial,
};

/// Signs in on twitch.tv for a hub and links the session. Never throws.
typedef TwitchWebSignInLauncher =
    Future<TwitchWebSignInResult> Function(
      NavigatorState navigator,
      TwitchSessionHub hub,
    );

/// What to tell the user about [result], and how bad it is. A failure names its
/// step and code, so that one report says what to look at.
(FushiNoticeSeverity, String) describeTwitchWebSignIn(
  TwitchWebSignInResult result,
) {
  final String? code = result.code;
  final FushiNoticeSeverity severity;
  final String text;
  if (code == null) {
    severity = FushiNoticeSeverity.success;
    text = TwitchText.webSignInLinked;
  } else if (result.step == TwitchWebSignInStep.clearAfter) {
    // Whatever stopped it, nobody knows whether the sign-in is out of the
    // browser.
    severity = FushiNoticeSeverity.warning;
    text = TwitchText.webSignInNotCleared;
  } else if (result.step == TwitchWebSignInStep.clearBefore) {
    severity = FushiNoticeSeverity.error;
    text = TwitchText.webSignInNotOpened;
  } else {
    severity = switch (code) {
      'cancelled' ||
      'cancelled_before_load' ||
      'busy' => FushiNoticeSeverity.info,
      _ => FushiNoticeSeverity.error,
    };
    text = TwitchText.webSignInFailure(code);
  }
  return (
    severity,
    <String>[
      text,
      if (result.cookiesLeft > 0)
        TwitchText.webSignInCookiesLeft(result.cookiesLeft),
      if (code != null && code != 'cancelled')
        TwitchText.webSignInWhere(result.step.name, code),
    ].join(' '),
  );
}

class TwitchPlaybackSection extends StatefulWidget {
  const TwitchPlaybackSection({
    required this.hub,
    this.webSignIn = signInToTwitchWeb,
    super.key,
  });

  final TwitchSessionHub hub;

  /// Opens Twitch's sign-in page. Replaceable in tests, which have no browser.
  final TwitchWebSignInLauncher webSignIn;

  @override
  State<TwitchPlaybackSection> createState() => _TwitchPlaybackSectionState();
}

class _TwitchPlaybackSectionState extends State<TwitchPlaybackSection>
    with TwitchActionRunner<TwitchPlaybackSection> {
  TwitchSessionHub get _hub => widget.hub;

  /// The proxy list is open while another source is still the active one.
  bool _browsingProxies = false;

  Future<void> _applySource(TwitchPlaybackSource value) async {
    if (!mounted) return;
    setState(() {
      errorText = null;
      infoText = null;
      _browsingProxies = value == TwitchPlaybackSource.proxy;
    });
    // The proxy source is chosen by picking a server from the list.
    if (value == TwitchPlaybackSource.proxy) return;
    try {
      await _hub.setPlaybackSource(value);
    } on Object catch (e) {
      if (mounted) setState(() => errorText = describeTwitchError(e));
    }
  }

  Future<void> _applyProxy(String choice) async {
    if (!mounted) return;
    setState(() {
      errorText = null;
      infoText = null;
    });
    try {
      await _hub.selectProxy(choice);
      if (mounted) setState(() => _browsingProxies = false);
    } on Object catch (e) {
      if (mounted) setState(() => errorText = describeTwitchError(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _hub,
      builder: (BuildContext context, Widget? _) => _content(context),
    );
  }

  Widget _content(BuildContext context) {
    final TwitchPrefsStore? prefs = _hub.prefs;
    if (prefs == null) return const SizedBox.shrink();
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final TwitchPlaybackSource source = prefs.playbackSource;
    final bool proxyActive = source == TwitchPlaybackSource.proxy;
    final bool browsing = _browsingProxies && !proxyActive;
    final TwitchPlaybackSource segment = browsing
        ? TwitchPlaybackSource.proxy
        : source;
    final TwitchProxyPreset? selectedPreset = proxyActive
        ? prefs.selectedProxyPreset
        : null;
    final bool automaticActive =
        proxyActive && prefs.proxyChoice == kTwitchProxyAutomatic;
    final TwitchProxyPreset? lastWorking = prefs.lastWorkingProxyPreset;
    return Column(
      key: const ValueKey<String>('twitch-playback'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const FushiSectionTitle(TwitchText.playbackSection),
        actionNotice(),
        TwitchGroup(
          padded: false,
          children: <Widget>[
            AdaptiveSettingsSegmentedRow<TwitchPlaybackSource>(
              title: TwitchText.playbackSourceTitle,
              subtitle: _playbackSourceSubtitle(segment),
              segments: <ButtonSegment<TwitchPlaybackSource>>[
                for (final TwitchPlaybackSource option
                    in TwitchPlaybackSource.values)
                  ButtonSegment<TwitchPlaybackSource>(
                    value: option,
                    label: Text(_playbackSourceLabel(option)),
                  ),
              ],
              selected: segment,
              onChanged: (TwitchPlaybackSource value) =>
                  unawaited(_applySource(value)),
            ),
          ],
        ),
        if (segment == TwitchPlaybackSource.officialPlayer)
          TwitchGroup(
            key: const ValueKey<String>('twitch-playback-official-card'),
            children: <Widget>[
              Text(
                TwitchText.officialPlayerCardTitle,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              const TwitchHint(TwitchText.officialPlayerCardBody, bottom: 0),
            ],
          ),
        if (segment == TwitchPlaybackSource.proxy)
          TwitchGroup(
            key: const ValueKey<String>('twitch-proxy-presets'),
            padded: false,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          TwitchText.proxyPresetTitle,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const TwitchPill(
                          TwitchText.proxyThirdPartyTag,
                          tone: TwitchPillTone.warning,
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    const TwitchHint(TwitchText.proxyPresetHint, bottom: 4),
                    if (browsing)
                      FushiInlineNotice(
                        key: const ValueKey<String>(
                          'twitch-proxy-browsing-note',
                        ),
                        severity: FushiNoticeSeverity.info,
                        message: TwitchText.proxyBrowsingNotice(
                          _playbackSourceLabel(source),
                        ),
                      ),
                  ],
                ),
              ),
              _ProxyChoiceRow(
                rowKey: const ValueKey<String>('twitch-proxy-row-auto'),
                title: TwitchText.proxyPresetAutoTitle,
                subtitle: lastWorking != null
                    ? TwitchText.proxyPresetAutoLastWorking(lastWorking.label)
                    : TwitchText.proxyPresetAutoSubtitle,
                selected: automaticActive,
                palette: palette,
                onTap: () => unawaited(_applyProxy(kTwitchProxyAutomatic)),
              ),
              for (final TwitchProxyProvider provider
                  in TwitchProxyProvider.values) ...<Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                  child: Text(
                    provider.label.toUpperCase(),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: palette.accentText,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.8,
                    ),
                  ),
                ),
                for (final TwitchProxyPreset preset in twitchProxyPresetsFor(
                  provider,
                ))
                  _ProxyChoiceRow(
                    rowKey: ValueKey<String>('twitch-proxy-row-${preset.id}'),
                    title: preset.label,
                    subtitle: twitchRedactEndpointUrl(
                      preset.baseUrl,
                    ).replaceFirst('https://', ''),
                    selected: preset.id == selectedPreset?.id,
                    palette: palette,
                    onTap: () => unawaited(_applyProxy(preset.id)),
                  ),
              ],
              if (proxyActive)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                  child: Text(
                    selectedPreset != null
                        ? TwitchText.proxySelectedSummary(
                            selectedPreset.label,
                            twitchRedactEndpointUrl(selectedPreset.baseUrl),
                          )
                        : lastWorking != null
                        ? TwitchText.proxyAutoLastWorkingSummary(
                            lastWorking.label,
                          )
                        : TwitchText.proxyAutoSummary,
                    key: const ValueKey<String>(
                      'twitch-proxy-selected-summary',
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: palette.textSecondary,
                    ),
                  ),
                ),
            ],
          ),
        _WebSessionCard(hub: _hub, signIn: widget.webSignIn),
      ],
    );
  }
}

/// Playing as the user: what it is, whether it is on, and the one thing to do
/// about it. The section rebuilds it with the hub.
class _WebSessionCard extends StatefulWidget {
  const _WebSessionCard({required this.hub, required this.signIn});

  final TwitchSessionHub hub;
  final TwitchWebSignInLauncher signIn;

  @override
  State<_WebSessionCard> createState() => _WebSessionCardState();
}

class _WebSessionCardState extends State<_WebSessionCard>
    with TwitchActionRunner<_WebSessionCard> {
  /// How the last sign-in from here went, until it is dismissed or something
  /// else is done.
  TwitchWebSignInResult? _result;

  TwitchSessionHub get _hub => widget.hub;

  Future<void> _run(Future<void> Function() action, {String? done}) {
    setState(() => _result = null);
    return runAction(action, done: done);
  }

  /// Starts the worker, which reads the stored session (nothing else).
  Future<void> _check() => _run(() async {
    await _hub.ensureReady();
  });

  Future<void> _remove() =>
      _run(_hub.removeWebSession, done: TwitchText.webSessionRemoved);

  /// The sign-in begins by emptying the browser of twitch.tv cookies, so it is
  /// asked about before anything runs. Whether it can start is checked again by
  /// the sign-in itself: the account can change while the question is open.
  Future<void> _signIn() async {
    final NavigatorState navigator = Navigator.of(context);
    final bool agreed = await showFushiConfirmDialog(
      context: context,
      title: TwitchText.webSessionConfirmTitle,
      message: TwitchText.webSessionConfirmBody,
      confirmLabel: TwitchText.webSessionConfirm,
      cancelLabel: TwitchText.webSessionConfirmCancel,
      icon: FushiIcons.login,
    );
    if (!agreed || !mounted) return;
    await _run(() async {
      final TwitchWebSignInResult result = await widget.signIn(navigator, _hub);
      if (mounted) setState(() => _result = result);
    });
  }

  @override
  Widget build(BuildContext context) {
    final TwitchWebSession? linked = _hub.webSession;
    final bool known = _hub.sessionState != TwitchSessionState.unknown;
    return TwitchGroup(
      key: const ValueKey<String>('twitch-web-session'),
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                TwitchText.webSessionTitle,
                style: Theme.of(
                  context,
                ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            const SizedBox(width: 8),
            if (busy)
              const TwitchSpinner()
            else if (known)
              TwitchPill(
                linked != null
                    ? TwitchText.webSessionOn
                    : TwitchText.webSessionOff,
                tone: linked != null
                    ? TwitchPillTone.good
                    : TwitchPillTone.neutral,
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (_hub.webSessionRejected)
          _notice(
            const ValueKey<String>('twitch-web-session-refused'),
            FushiNoticeSeverity.warning,
            TwitchText.webSessionRefused,
            _hub.dismissWebSessionRejection,
          ),
        // "Signed in" is over once the session is.
        if (_result case final TwitchWebSignInResult result
            when !result.linked || linked != null)
          _resultNotice(result),
        actionNotice(),
        if (linked != null) ..._linkedBody(linked) else ..._unlinkedBody(),
      ],
    );
  }

  Widget _resultNotice(TwitchWebSignInResult result) {
    final (FushiNoticeSeverity severity, String text) = describeTwitchWebSignIn(
      result,
    );
    return _notice(
      const ValueKey<String>('twitch-web-sign-in-result'),
      severity,
      text,
      () => setState(() => _result = null),
    );
  }

  Widget _notice(
    Key key,
    FushiNoticeSeverity severity,
    String message,
    VoidCallback onDismiss,
  ) => Padding(
    padding: const EdgeInsets.only(bottom: kTwitchGroupGap),
    child: FushiInlineNotice(
      key: key,
      severity: severity,
      message: message,
      actions: <Widget>[
        FushiTextButton(
          onPressed: onDismiss,
          child: const Text(TwitchText.dismiss),
        ),
      ],
    ),
  );

  /// It can be removed whatever the video source is.
  List<Widget> _linkedBody(TwitchWebSession linked) => <Widget>[
    TwitchHint(TwitchText.webSessionLinkedAs(linked.login), bottom: 8),
    if (!_hub.directPlaybackAllowed)
      const TwitchHint(TwitchText.webSessionOfficialLinkedNote, bottom: 8)
    else if (_hub.hasActiveResolverEndpoints)
      const TwitchHint(TwitchText.webSessionProxyNote, bottom: 8),
    const TwitchHint(TwitchText.webSessionRisk, bottom: 8),
    const TwitchHint(TwitchText.webSessionRemoveNote),
    _buttons(<Widget>[_removeButton(TwitchText.webSessionRemove)]),
  ];

  List<Widget> _unlinkedBody() {
    final bool official = !_hub.directPlaybackAllowed;
    return <Widget>[
      const TwitchHint(TwitchText.webSessionAbout, bottom: 8),
      const TwitchHint(TwitchText.webSessionRisk, bottom: 8),
      const TwitchHint(TwitchText.webSessionBrowserNote),
      if (official) const TwitchHint(TwitchText.webSessionOfficialNote),
      ...switch (_hub.sessionState) {
        TwitchSessionState.signedIn => <Widget>[
          if (!official)
            _buttons(<Widget>[
              FushiFilledButton.icon(
                onPressed: busy ? null : () => unawaited(_signIn()),
                icon: const FushiIcon(FushiIcons.login),
                label: const Text(TwitchText.webSessionSignIn),
              ),
            ]),
        ],
        TwitchSessionState.signedOut => <Widget>[
          if (!official)
            const TwitchHint(TwitchText.webSessionNeedsAccount, bottom: 0),
        ],
        TwitchSessionState.unknown => _unknownBody(),
      },
    ];
  }

  /// No worker has read the stored session, so it is neither on nor off. One
  /// that is saved can be removed all the same, also when Twitch cannot start.
  List<Widget> _unknownBody() {
    if (_hub.status == TwitchHubStatus.starting) {
      return const <Widget>[
        TwitchHint(TwitchText.webSessionChecking, bottom: 0),
      ];
    }
    return <Widget>[
      TwitchHint(
        _hub.canStart
            ? TwitchText.webSessionUnknown
            : TwitchText.webSessionNeedsTwitch,
      ),
      _buttons(<Widget>[
        if (_hub.canStart)
          FushiOutlinedButton.icon(
            onPressed: busy ? null : () => unawaited(_check()),
            icon: const FushiIcon(FushiIcons.refresh),
            label: const Text(TwitchText.webSessionCheck),
          ),
        _removeButton(TwitchText.webSessionRemoveSaved),
      ]),
    ];
  }

  Widget _removeButton(String label) => FushiOutlinedButton.icon(
    onPressed: busy ? null : () => unawaited(_remove()),
    icon: const FushiIcon(FushiIcons.delete),
    label: Text(label),
  );

  Widget _buttons(List<Widget> buttons) =>
      Wrap(spacing: 8, runSpacing: 8, children: buttons);
}

/// PurpleTV-style single-choice proxy row with Twitch purple selection state.
class _ProxyChoiceRow extends StatelessWidget {
  const _ProxyChoiceRow({
    required this.rowKey,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.palette,
    required this.onTap,
  });

  final Key rowKey;
  final String title;
  final String subtitle;
  final bool selected;
  final TwitchPalette palette;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: selected ? palette.accentSubtle : Colors.transparent,
        border: Border(top: BorderSide(color: palette.border, width: 0.5)),
      ),
      child: Semantics(
        selected: selected,
        button: true,
        label: title,
        child: FushiPlainButton(
          key: rowKey,
          onPressed: onTap,
          borderRadius: BorderRadius.zero,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        title,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: palette.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: palette.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                SizedBox.square(
                  dimension: 22,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: selected ? palette.accent : Colors.transparent,
                      border: Border.all(
                        color: selected ? palette.accent : palette.border,
                        width: 2,
                      ),
                    ),
                    child: selected
                        ? const Center(
                            child: FushiIcon(
                              FushiIcons.check,
                              size: 14,
                              color: Colors.white,
                            ),
                          )
                        : null,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
