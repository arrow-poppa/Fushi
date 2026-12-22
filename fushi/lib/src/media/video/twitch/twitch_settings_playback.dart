/// Playback source settings for Twitch, styled after Twitch / PurpleTV:
/// choose between Automatic (default — Fushi's libmpv player via built-in
/// proxy failover, trying the chosen or last working server first), user-
/// configured Custom HTTPS endpoints, or Twitch's Official embedded player,
/// and opt in (off by default) to Twitch's own internal API as the step after
/// the proxies.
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
import 'package:fushi/src/utils/components/fushi_inline_notice.dart';
import 'package:fushi/src/utils/components/fushi_section_title.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/components/settings_shared.dart'
    show AdaptiveSettingsSegmentedRow, AdaptiveSettingsSwitchRow;
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:material_ui/material_ui.dart';

const List<TwitchPlaybackSource> _kVisiblePlaybackSources =
    <TwitchPlaybackSource>[
      TwitchPlaybackSource.automatic,
      TwitchPlaybackSource.customEndpoint,
      TwitchPlaybackSource.officialPlayer,
    ];

TwitchPlaybackSource _segmentOf(TwitchPlaybackSource source) =>
    source == TwitchPlaybackSource.proxyPreset
    ? TwitchPlaybackSource.automatic
    : source;

String _playbackSourceSubtitle(TwitchPlaybackSource source) => switch (source) {
  TwitchPlaybackSource.automatic ||
  TwitchPlaybackSource.proxyPreset => TwitchText.playbackSourceAutomaticHint,
  TwitchPlaybackSource.customEndpoint => TwitchText.playbackSourceCustomHint,
  TwitchPlaybackSource.officialPlayer => TwitchText.playbackSourceOfficialHint,
};

String _playbackSourceLabel(TwitchPlaybackSource source) => switch (source) {
  TwitchPlaybackSource.automatic ||
  TwitchPlaybackSource.proxyPreset => TwitchText.playbackSourceAutomatic,
  TwitchPlaybackSource.customEndpoint => TwitchText.playbackSourceCustom,
  TwitchPlaybackSource.officialPlayer => TwitchText.playbackSourceOfficial,
};

class TwitchPlaybackSection extends StatefulWidget {
  const TwitchPlaybackSection({required this.hub, super.key});

  final TwitchSessionHub hub;

  @override
  State<TwitchPlaybackSection> createState() => _TwitchPlaybackSectionState();
}

class _TwitchPlaybackSectionState extends State<TwitchPlaybackSection>
    with TwitchActionRunner<TwitchPlaybackSection> {
  TwitchSessionHub get _hub => widget.hub;

  Future<void> _applySource(TwitchPlaybackSource value) async {
    if (!mounted) return;
    setState(() {
      errorText = null;
      infoText = null;
    });
    try {
      await _hub.setPlaybackSource(value);
    } on Object catch (e) {
      if (mounted) setState(() => errorText = describeTwitchError(e));
    }
  }

  Future<void> _applyPreset(String presetId) async {
    if (!mounted) return;
    setState(() {
      errorText = null;
      infoText = null;
    });
    try {
      await _hub.setProxyPreset(presetId);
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
    final TwitchPlaybackSource segment = _segmentOf(source);
    final TwitchProxyPreset? selectedPreset = prefs.selectedProxyPreset;
    final TwitchProxyPreset? lastWorking = prefs.lastWorkingProxyPreset;
    final bool showProxyPicker = segment == TwitchPlaybackSource.automatic;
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
              subtitle: _playbackSourceSubtitle(source),
              segments: <ButtonSegment<TwitchPlaybackSource>>[
                for (final TwitchPlaybackSource option
                    in _kVisiblePlaybackSources)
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
        if (segment != TwitchPlaybackSource.officialPlayer)
          TwitchGroup(
            key: const ValueKey<String>('twitch-internal-api'),
            padded: false,
            children: <Widget>[
              AdaptiveSettingsSwitchRow(
                key: const ValueKey<String>('twitch-internal-api-switch'),
                title: TwitchText.internalApiTitle,
                subtitle: TwitchText.internalApiHint,
                value: prefs.useInternalApi,
                onChanged: busy
                    ? null
                    : (bool value) => unawaited(
                        runAction(() => _hub.setUseInternalApi(value)),
                      ),
              ),
              if (prefs.useInternalApi)
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 0, 16, 14),
                  child: FushiInlineNotice(
                    key: ValueKey<String>('twitch-internal-api-notice'),
                    severity: FushiNoticeSeverity.warning,
                    message: TwitchText.internalApiOnNotice,
                  ),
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
        if (showProxyPicker)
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
                  ],
                ),
              ),
              _ProxyChoiceRow(
                rowKey: const ValueKey<String>('twitch-proxy-row-auto'),
                title: TwitchText.proxyPresetAutoTitle,
                subtitle: lastWorking != null
                    ? TwitchText.proxyPresetAutoLastWorking(lastWorking.label)
                    : TwitchText.proxyPresetAutoSubtitle,
                selected: selectedPreset == null,
                palette: palette,
                onTap: () => unawaited(_applyPreset(kTwitchProxyPresetAutoId)),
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
                    onTap: () => unawaited(_applyPreset(preset.id)),
                  ),
              ],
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
                  key: const ValueKey<String>('twitch-proxy-selected-summary'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: palette.textSecondary,
                  ),
                ),
              ),
            ],
          ),
      ],
    );
  }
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
