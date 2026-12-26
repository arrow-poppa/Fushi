/// The network part of the Twitch settings: endpoint health, the opt-in request
/// filter and the diagnostics (event transport and the native client's
/// counters).
///
/// Health and the filter statistics need the worker, so their buttons start it
/// through the hub (which refuses when the gate, the switch or the Client ID
/// forbid it). Everything shown is a count, a state or a short code: never an
/// address, a header or a response.
library;

import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:fushi/src/media/video/twitch/twitch_chat_trace.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_common.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_web_sign_in.dart'
    show TwitchWebSignInResult;
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_section_title.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/components/settings_shared.dart'
    show AdaptiveSettingsSegmentedRow, AdaptiveSettingsSwitchRow;
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi_twitch/fushi_twitch.dart'
    show EndpointHealthStatus, RequestFilterStats;
import 'package:material_ui/material_ui.dart';

// ── health ───────────────────────────────────────────────────────────────────

class TwitchHealthSection extends StatefulWidget {
  const TwitchHealthSection({required this.hub, super.key});

  final TwitchSessionHub hub;

  @override
  State<TwitchHealthSection> createState() => _TwitchHealthSectionState();
}

class _TwitchHealthSectionState extends State<TwitchHealthSection>
    with TwitchActionRunner<TwitchHealthSection> {
  bool _checked = false;

  TwitchSessionHub get _hub => widget.hub;

  Future<void> _check() => runAction(() async {
    await _hub.checkHealth(probe: true);
    if (mounted) setState(() => _checked = true);
  });

  Widget _row(BuildContext context, EndpointHealthStatus status) {
    final ThemeData theme = Theme.of(context);
    final int cooldown = status.cooldownRemaining.inSeconds;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Text(
                status.name.isNotEmpty ? status.name : status.id,
                style: theme.textTheme.titleSmall,
              ),
              TwitchPill(
                TwitchText.healthState(status.state),
                tone: twitchHealthTone(status.state),
              ),
            ],
          ),
          Text(
            TwitchText.healthDetail(
              successes: status.successes,
              failures: status.failures,
              latencyMs: status.lastLatency?.inMilliseconds,
              lastError: status.lastError,
            ),
            style: theme.textTheme.bodySmall,
          ),
          if (cooldown > 0)
            Text(
              TwitchText.cooldownRemaining(cooldown),
              style: theme.textTheme.bodySmall,
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool hasProfiles = _hub.effectiveResolverConfig().profiles.isNotEmpty;
    final bool officialActive =
        _hub.playbackSource == TwitchPlaybackSource.officialPlayer &&
        !hasProfiles;
    final List<EndpointHealthStatus> health = _hub.health;
    final bool canStart = _hub.canStart;
    return Column(
      key: const ValueKey<String>('twitch-health'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const FushiSectionTitle(TwitchText.healthSection),
        actionNotice(),
        TwitchGroup(
          children: <Widget>[
            if (!hasProfiles)
              TwitchHint(
                officialActive
                    ? TwitchText.healthOfficialActive
                    : TwitchText.healthNoEndpoints,
                bottom: 0,
              )
            else ...<Widget>[
              if (health.isEmpty)
                TwitchHint(
                  _checked
                      ? TwitchText.healthNone
                      : TwitchText.healthNotChecked,
                ),
              for (final EndpointHealthStatus status in health)
                _row(context, status),
              Align(
                alignment: Alignment.centerLeft,
                child: FushiOutlinedButton.icon(
                  onPressed: busy || !canStart
                      ? null
                      : () => unawaited(_check()),
                  icon: const FushiIcon(FushiIcons.refresh),
                  label: Text(
                    busy ? TwitchText.healthChecking : TwitchText.healthCheck,
                  ),
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

// ── request filter ───────────────────────────────────────────────────────────

class TwitchFilterSection extends StatefulWidget {
  const TwitchFilterSection({required this.hub, super.key});

  final TwitchSessionHub hub;

  @override
  State<TwitchFilterSection> createState() => _TwitchFilterSectionState();
}

class _TwitchFilterSectionState extends State<TwitchFilterSection>
    with TwitchActionRunner<TwitchFilterSection> {
  late final TextEditingController _block;
  late final TextEditingController _allow;
  late bool _enabled;
  late bool _builtin;
  RequestFilterStats? _stats;

  TwitchSessionHub get _hub => widget.hub;

  @override
  void initState() {
    super.initState();
    final TwitchFilterSettings filter =
        _hub.prefs?.filter ?? const TwitchFilterSettings();
    _block = TextEditingController(text: filter.block.join('\n'));
    _allow = TextEditingController(text: filter.allow.join('\n'));
    _enabled = filter.enabled;
    _builtin = filter.builtin;
  }

  @override
  void dispose() {
    _block.dispose();
    _allow.dispose();
    super.dispose();
  }

  Future<void> _apply() => runAction(() async {
    final TwitchFilterSettings next = TwitchFilterSettings(
      enabled: _enabled,
      builtin: _builtin,
      block: parseTwitchFilterRules(_block.text),
      allow: parseTwitchFilterRules(_allow.text),
    );
    await _hub.saveFilter(next);
    if (!mounted) return;
    // Show what was kept: trimmed, without duplicates, within the limit.
    _block.text = next.block.join('\n');
    _allow.text = next.allow.join('\n');
    setState(() {});
  }, done: TwitchText.filterApplied);

  Future<void> _refreshStats() => runAction(() async {
    final RequestFilterStats stats = await _hub.filterStats();
    if (mounted) setState(() => _stats = stats);
  });

  @override
  Widget build(BuildContext context) {
    final RequestFilterStats? stats = _stats;
    final bool canStart = _hub.canStart;
    return Column(
      key: const ValueKey<String>('twitch-filter'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const FushiSectionTitle(TwitchText.filterSection),
        const TwitchHint(TwitchText.filterHint),
        actionNotice(),
        TwitchGroup(
          padded: false,
          children: <Widget>[
            AdaptiveSettingsSwitchRow(
              title: TwitchText.filterEnable,
              value: _enabled,
              onChanged: (bool value) => setState(() => _enabled = value),
            ),
            AdaptiveSettingsSwitchRow(
              title: TwitchText.filterBuiltin,
              value: _builtin,
              onChanged: (bool value) => setState(() => _builtin = value),
            ),
          ],
        ),
        TwitchGroup(
          children: <Widget>[
            FushiTextField(
              controller: _block,
              labelText: TwitchText.filterBlock,
              helperText: TwitchText.filterRulesHelp,
              minLines: 3,
              maxLines: 8,
              keyboardType: TextInputType.multiline,
              autocorrect: false,
            ),
            const SizedBox(height: 12),
            FushiTextField(
              controller: _allow,
              labelText: TwitchText.filterAllow,
              minLines: 2,
              maxLines: 6,
              keyboardType: TextInputType.multiline,
              autocorrect: false,
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                FushiFilledButton(
                  onPressed: busy ? null : () => unawaited(_apply()),
                  child: const Text(TwitchText.filterApply),
                ),
                FushiOutlinedButton.icon(
                  onPressed: busy || !canStart
                      ? null
                      : () => unawaited(_refreshStats()),
                  icon: const FushiIcon(FushiIcons.refresh),
                  label: const Text(TwitchText.filterRefreshStats),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TwitchHint(
              stats == null
                  ? TwitchText.filterStatsNone
                  : TwitchText.filterStats(
                      blocked: stats.blockedCount,
                      allowed: stats.allowedCount,
                      domainRules: stats.domainRules,
                      urlRules: stats.urlRules,
                      allowRules: stats.allowRules,
                      builtinRules: stats.builtinRules,
                    ),
              bottom: 0,
            ),
          ],
        ),
      ],
    );
  }
}

// ── diagnostics ──────────────────────────────────────────────────────────────

/// The client's counters as plain text, for the screen and for "Copy". Counts
/// and states only: nothing here comes from a request or a response.
String twitchDiagnosticsText(TwitchDiagnostics d) {
  final String fallback = d.usingFallbackTransport ? ' (fallback)' : '';
  return <String>[
    'bridge: ${d.bridgeState.name}',
    'event transport: ${d.activeTransport.name}$fallback',
    'abi: ${d.negotiatedAbi}',
    'worker crashed: ${d.workerCrashed} (crashes ${d.crashCount}, '
        'reclaimed ${d.reclaimedCrashCount}, '
        'crash reclaimed ${d.crashReclaimed})',
    'retired bridges: pending ${d.pendingRetiredBridges}, '
        'overflowed ${d.overflowedRetiredBridges}',
    'teardown: confirmed ${d.teardownConfirmed}, '
        'close timed out ${d.closeTimedOut}',
    'binary lane: polls ${d.binaryPolls}, '
        'decode failures ${d.binaryDecodeFailures}',
    'wakeups: handled ${d.wakeupsHandled}, '
        'stale ignored ${d.staleWakeupsIgnored}, '
        'stale events dropped ${d.staleEventsDropped}',
    if (d.lastPlaybackFailure != null)
      'last playback failure: ${d.lastPlaybackFailure}',
    ..._webSessionLines(d.webSessionLinked, d.lastWebSignIn),
    ..._chatLines(d.chat),
  ].join('\n');
}

/// The user's web session: whether one is linked, and which step the last
/// sign-in on twitch.tv reached and with which code. Neither the session nor
/// whose it is.
List<String> _webSessionLines(bool? linked, TwitchWebSignInResult? last) =>
    <String>[
      switch (linked) {
        true => 'web session: linked',
        false => 'web session: not linked',
        null => 'web session: unknown',
      },
      if (last != null)
        'web sign-in: ${last.step.name} ${last.code ?? 'ok'}, '
            'cookies left ${last.cookiesLeft}',
    ];

/// The last chat a player asked for: enough to tell a chat that never joined
/// from one that joined and received nothing.
List<String> _chatLines(TwitchChatTrace? chat) {
  if (chat == null) return <String>['chat: none since the app started'];
  final int? age = chat.secondsSinceLastJoin;
  final String code = chat.code == null ? '' : ' (${chat.code})';
  return <String>[
    'chat: ${chat.player.name} player, '
        'panel attached ${chat.viewerAttached}, '
        'joins ${chat.joinsStarted} started, ${chat.joinsSucceeded} succeeded, '
        '${chat.joinsFailed} failed, '
        'last join ${age == null ? '-' : '$age s ago'}',
    'chat session: ${chat.state ?? 'none'}$code',
    'chat counts: messages ${chat.messages}, resyncs ${chat.resyncs}, '
        'sends failed ${chat.sendFailures}, other sessions: '
        '${chat.otherSessionMessages} messages, '
        '${chat.otherSessionEvents} events',
  ];
}

class TwitchDiagnosticsSection extends StatefulWidget {
  const TwitchDiagnosticsSection({required this.hub, super.key});

  final TwitchSessionHub hub;

  @override
  State<TwitchDiagnosticsSection> createState() =>
      _TwitchDiagnosticsSectionState();
}

class _TwitchDiagnosticsSectionState extends State<TwitchDiagnosticsSection>
    with TwitchActionRunner<TwitchDiagnosticsSection> {
  TwitchSessionHub get _hub => widget.hub;

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) setState(() => infoText = TwitchText.diagnosticsCopied);
  }

  @override
  Widget build(BuildContext context) {
    final TwitchPrefsStore? prefs = _hub.prefs;
    if (prefs == null) return const SizedBox.shrink();
    final TwitchDiagnostics? diagnostics = _hub.diagnostics;
    final ThemeData theme = Theme.of(context);
    return Column(
      key: const ValueKey<String>('twitch-diagnostics'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const FushiSectionTitle(TwitchText.diagnosticsSection),
        actionNotice(),
        TwitchGroup(
          padded: false,
          children: <Widget>[
            AdaptiveSettingsSegmentedRow<String>(
              title: TwitchText.transportTitle,
              subtitle: TwitchText.transportHint,
              segments: <ButtonSegment<String>>[
                for (final String transport in kTwitchEventTransports)
                  ButtonSegment<String>(
                    value: transport,
                    label: Text(TwitchText.transportLabel(transport)),
                  ),
              ],
              selected: prefs.eventTransport,
              onChanged: (String value) =>
                  unawaited(_hub.setEventTransport(value)),
            ),
          ],
        ),
        TwitchGroup(
          children: <Widget>[
            if (diagnostics == null)
              const TwitchHint(TwitchText.diagnosticsEmpty, bottom: 0)
            else ...<Widget>[
              SelectableText(
                twitchDiagnosticsText(diagnostics),
                key: const ValueKey<String>('twitch-diagnostics-text'),
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  FushiOutlinedButton.icon(
                    onPressed: () => setState(() {}),
                    icon: const FushiIcon(FushiIcons.refresh),
                    label: const Text(TwitchText.diagnosticsRefresh),
                  ),
                  FushiOutlinedButton.icon(
                    onPressed: () =>
                        unawaited(_copy(twitchDiagnosticsText(diagnostics))),
                    icon: const FushiIcon(FushiIcons.copy),
                    label: const Text(TwitchText.diagnosticsCopy),
                  ),
                ],
              ),
            ],
          ],
        ),
      ],
    );
  }
}
