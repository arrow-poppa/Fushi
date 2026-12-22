/// The Twitch settings: the switch and the worker, the Client ID, the account,
/// the feed, the live resolver (profiles, routing, health), the request filter
/// and the diagnostics, in one place.
///
/// It is both a body of the Settings app (Services -> Twitch, `standalone:
/// false`: a plain column that lives in the settings page's own scroller) and a
/// full page the Twitch tab pushes (`standalone: true`, the default: its own
/// scaffold).
///
/// Only reachable on a build with the Twitch opt-in ([isTwitchSourcesAvailable]
/// through the hub's status): the gate is checked before anything is read, so a
/// gated-off build never touches storage or the native library from here.
/// Opening the page reads the settings and nothing else: the worker only starts
/// when the user asks (Start, Sign in, Check now, ...).
///
/// Every file of the Twitch settings imports design-system widgets and its own
/// leaves only (never the app model or a page), so none of them joins an import
/// cycle.
library;

import 'dart:async';

import 'package:fushi/src/media/video/twitch/twitch_language_picker.dart';
import 'package:fushi/src/media/video/twitch/twitch_languages.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_account.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_client_id.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_common.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_endpoints.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_network.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_playback.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/utils/components/fushi_design_tokens.dart';
import 'package:fushi/src/utils/components/fushi_floating_chrome.dart';
import 'package:fushi/src/utils/components/fushi_inline_notice.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_section_title.dart';
import 'package:fushi/src/utils/components/fushi_staggered_entrance.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi/src/utils/components/settings_shared.dart'
    show AdaptiveSettingsSegmentedRow, AdaptiveSettingsSwitchRow;
import 'package:fushi_core/fushi_core.dart' show FushiDatabase;
import 'package:material_ui/material_ui.dart';

/// The label of [status] in the overview.
String twitchStatusLabel(TwitchHubStatus status) => switch (status) {
  TwitchHubStatus.unavailable => TwitchText.statusUnavailable,
  TwitchHubStatus.disabled => TwitchText.statusDisabled,
  TwitchHubStatus.needsClientId => TwitchText.statusNeedsClientId,
  TwitchHubStatus.idle => TwitchText.statusIdle,
  TwitchHubStatus.starting => TwitchText.statusStarting,
  TwitchHubStatus.ready => TwitchText.statusReady,
  TwitchHubStatus.failed => TwitchText.statusFailed,
  TwitchHubStatus.crashed => TwitchText.statusCrashed,
};

/// The tint of [status]'s pill.
TwitchPillTone twitchStatusTone(TwitchHubStatus status) => switch (status) {
  TwitchHubStatus.ready => TwitchPillTone.good,
  TwitchHubStatus.needsClientId => TwitchPillTone.warning,
  TwitchHubStatus.failed || TwitchHubStatus.crashed => TwitchPillTone.bad,
  TwitchHubStatus.unavailable ||
  TwitchHubStatus.disabled ||
  TwitchHubStatus.idle ||
  TwitchHubStatus.starting => TwitchPillTone.neutral,
};

/// A sentence under the status pill, or null when the label says it all.
/// [errorCode] is the hub's short code of the last failed start; the text never
/// carries more than that code maps to.
String? twitchStatusDetail(TwitchHubStatus status, {String? errorCode}) =>
    switch (status) {
      TwitchHubStatus.needsClientId => TwitchText.settingsNeedsClientId,
      TwitchHubStatus.idle => TwitchText.startWorkerHint,
      TwitchHubStatus.ready => TwitchText.workerRunning,
      TwitchHubStatus.failed => TwitchText.errorFor(
        errorCode ?? TwitchText.unexpected,
      ),
      TwitchHubStatus.crashed => TwitchText.errorFor(TwitchHubCode.crashed),
      TwitchHubStatus.unavailable ||
      TwitchHubStatus.disabled ||
      TwitchHubStatus.starting => null,
    };

class TwitchSettingsPage extends StatefulWidget {
  const TwitchSettingsPage({
    required this.database,
    super.key,
    this.standalone = true,
    this.hub,
  });

  /// The app database the preferences live in.
  final FushiDatabase database;

  /// A full page with its own scaffold (pushed from the Twitch tab) instead of
  /// a body inside the Settings app.
  final bool standalone;

  /// The session to configure. Null is the app's single session
  /// ([TwitchSessionHub.instance]); tests pass their own.
  final TwitchSessionHub? hub;

  @override
  State<TwitchSettingsPage> createState() => _TwitchSettingsPageState();
}

class _TwitchSettingsPageState extends State<TwitchSettingsPage> {
  late final TwitchSessionHub _hub;

  @override
  void initState() {
    super.initState();
    _hub = widget.hub ?? TwitchSessionHub.instance;
    // Reads the settings (no native library, no network). A no-op on a build
    // without Twitch.
    unawaited(_hub.prepare(widget.database));
  }

  @override
  Widget build(BuildContext context) {
    final Widget body = ListenableBuilder(
      listenable: _hub,
      builder: (BuildContext context, Widget? _) => _body(context),
    );
    if (!widget.standalone) return TwitchThemeScope(child: body);
    return TwitchThemeScope(
      child: FushiPageScaffold(
        title: TwitchText.settingsTitle,
        body: Builder(
          builder: (BuildContext context) => FushiFloatingChromeInset(
            top: MediaQuery.paddingOf(context).top,
            child: ListView(
              padding: EdgeInsets.only(
                top: FushiFloatingChromeInset.of(context) + 8,
                bottom: MediaQuery.paddingOf(context).bottom + 32,
              ),
              children: <Widget>[body],
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final double inset = FushiDesignTokens.of(context).spacing.rowHorizontal;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: inset),
      child: Column(
        key: const ValueKey<String>('twitch-settings'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: _children(),
      ),
    );
  }

  List<Widget> _children() {
    if (_hub.status == TwitchHubStatus.unavailable) {
      return const <Widget>[Text(TwitchText.settingsNotAvailable)];
    }
    if (!_hub.prepared) {
      return const <Widget>[_Loading()];
    }
    final bool showCustomEndpoints =
        _hub.playbackSource == TwitchPlaybackSource.customEndpoint;
    final List<(String, Widget)> sections = <(String, Widget)>[
      ('overview', TwitchOverviewSection(hub: _hub)),
      ('client-id', TwitchClientIdSection(hub: _hub)),
      ('account', TwitchAccountSection(hub: _hub)),
      ('feed', TwitchFeedSettingsSection(hub: _hub)),
      ('playback', TwitchPlaybackSection(hub: _hub)),
      if (showCustomEndpoints) ...<(String, Widget)>[
        ('endpoints', TwitchEndpointsSection(hub: _hub)),
        ('routing', TwitchRoutingSection(hub: _hub)),
      ],
      ('health', TwitchHealthSection(hub: _hub)),
      ('filter', TwitchFilterSection(hub: _hub)),
      ('diagnostics', TwitchDiagnosticsSection(hub: _hub)),
    ];
    return <Widget>[
      FushiEntranceScope(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (int i = 0; i < sections.length; i++)
              FushiStaggeredEntrance(
                key: ValueKey<String>('twitch-section-${sections[i].$1}'),
                index: i,
                child: sections[i].$2,
              ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    ];
  }
}

/// The settings are being read.
class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: 24),
      child: Row(
        children: <Widget>[
          TwitchSpinner(),
          SizedBox(width: 12),
          Expanded(child: Text(TwitchText.settingsLoading)),
        ],
      ),
    );
  }
}

// ── overview ─────────────────────────────────────────────────────────────────

/// The master switch, the worker's state and the buttons that start or
/// restart it.
class TwitchOverviewSection extends StatefulWidget {
  const TwitchOverviewSection({required this.hub, super.key});

  final TwitchSessionHub hub;

  @override
  State<TwitchOverviewSection> createState() => _TwitchOverviewSectionState();
}

class _TwitchOverviewSectionState extends State<TwitchOverviewSection>
    with TwitchActionRunner<TwitchOverviewSection> {
  TwitchSessionHub get _hub => widget.hub;

  Future<void> _start() => runAction(() async {
    await _hub.ensureReady();
  });

  Future<void> _restart() => runAction(_hub.restart);

  Widget _restartNotice() => Padding(
    padding: const EdgeInsets.only(bottom: kTwitchGroupGap),
    child: FushiInlineNotice(
      severity: FushiNoticeSeverity.info,
      message: TwitchText.restartNeeded,
      actions: <Widget>[
        FushiTextButton(
          onPressed: busy ? null : () => unawaited(_restart()),
          child: const Text(TwitchText.restartWorker),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final TwitchPrefsStore? prefs = _hub.prefs;
    if (prefs == null) return const SizedBox.shrink();
    final ThemeData theme = Theme.of(context);
    final TwitchHubStatus status = _hub.status;
    final String? detail = twitchStatusDetail(
      status,
      errorCode: _hub.errorCode,
    );
    final String? configError = _hub.configErrorCode;
    final bool canStart = _hub.canStart;
    final bool working = status == TwitchHubStatus.starting;
    final bool running = status == TwitchHubStatus.ready;
    final bool broken =
        status == TwitchHubStatus.failed || status == TwitchHubStatus.crashed;
    return Column(
      key: const ValueKey<String>('twitch-overview'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const FushiSectionTitle(TwitchText.workerSection),
        actionNotice(),
        if (_hub.restartNeeded) _restartNotice(),
        if (configError != null)
          Padding(
            padding: const EdgeInsets.only(bottom: kTwitchGroupGap),
            child: FushiInlineNotice(
              severity: FushiNoticeSeverity.warning,
              message: TwitchText.errorFor(configError),
            ),
          ),
        TwitchGroup(
          padded: false,
          children: <Widget>[
            AdaptiveSettingsSwitchRow(
              title: TwitchText.activeTitle,
              subtitle: TwitchText.activeHint,
              value: prefs.active,
              onChanged: busy
                  ? null
                  : (bool value) =>
                        unawaited(runAction(() => _hub.setActive(value))),
            ),
          ],
        ),
        TwitchGroup(
          children: <Widget>[
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                Text(TwitchText.name, style: theme.textTheme.titleSmall),
                TwitchPill(
                  twitchStatusLabel(status),
                  tone: twitchStatusTone(status),
                ),
                if (working) const TwitchSpinner(),
              ],
            ),
            if (detail != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                detail,
                key: const ValueKey<String>('twitch-status-detail'),
                style: theme.textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                if (!running && !broken)
                  FushiFilledButton(
                    onPressed: busy || working || !canStart
                        ? null
                        : () => unawaited(_start()),
                    child: Text(
                      busy || working
                          ? TwitchText.working
                          : TwitchText.startWorker,
                    ),
                  ),
                if (running || broken)
                  FushiOutlinedButton(
                    onPressed: busy || working || !canStart
                        ? null
                        : () => unawaited(_restart()),
                    child: const Text(TwitchText.restartWorker),
                  ),
              ],
            ),
            if (running || broken) ...<Widget>[
              const SizedBox(height: 8),
              const TwitchHint(TwitchText.restartHint, bottom: 0),
            ],
          ],
        ),
      ],
    );
  }
}

// ── feed ─────────────────────────────────────────────────────────────────────

/// What the Twitch feed lists: the languages and the latency profile of the
/// streams it opens. Both are the user's own and independent from the app
/// language and the language being learned.
class TwitchFeedSettingsSection extends StatelessWidget {
  const TwitchFeedSettingsSection({required this.hub, super.key});

  final TwitchSessionHub hub;

  @override
  Widget build(BuildContext context) {
    // The hub forwards the preferences' changes, so the chips follow a tap
    // wherever the section is shown.
    return ListenableBuilder(
      listenable: hub,
      builder: (BuildContext context, Widget? _) => _content(context),
    );
  }

  Widget _content(BuildContext context) {
    final TwitchPrefsStore? prefs = hub.prefs;
    if (prefs == null) return const SizedBox.shrink();
    final ThemeData theme = Theme.of(context);
    final List<String> selected = prefs.feedLanguages;
    return Column(
      key: const ValueKey<String>('twitch-feed-settings'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const FushiSectionTitle(TwitchText.feedSection),
        TwitchGroup(
          padded: false,
          children: [
            AdaptiveSettingsSegmentedRow<TwitchFeedTab>(
              title: TwitchText.startTabTitle,
              subtitle: TwitchText.startTabHint,
              segments: [
                for (final tab in TwitchFeedTab.values)
                  ButtonSegment<TwitchFeedTab>(
                    value: tab,
                    label: Text(tab.title),
                  ),
              ],
              selected: prefs.startTab,
              onChanged: (tab) => unawaited(prefs.setStartTab(tab)),
            ),
          ],
        ),
        TwitchGroup(
          children: <Widget>[
            Text(
              TwitchText.feedLanguagesTitle,
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            const TwitchHint(TwitchText.feedLanguagesHint),
            FushiPlainButton(
              key: const ValueKey<String>('twitch-settings-languages-row'),
              onPressed: () => unawaited(
                showTwitchLanguagePicker(
                  context,
                  selected: selected,
                  onApply: (List<String> next) =>
                      unawaited(prefs.setFeedLanguages(next)),
                ),
              ),
              borderRadius: BorderRadius.circular(10),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: TwitchPalette.of(context).surfaceElevated,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: selected.isEmpty
                        ? TwitchPalette.of(context).border
                        : TwitchPalette.of(context).accent,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 11,
                  ),
                  child: Row(
                    children: <Widget>[
                      FushiIcon(
                        FushiIcons.language,
                        size: 18,
                        color: selected.isEmpty
                            ? TwitchPalette.of(context).textSecondary
                            : TwitchPalette.of(context).accentText,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          twitchLanguageFilterSummary(selected),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: selected.isEmpty
                                ? TwitchPalette.of(context).textPrimary
                                : TwitchPalette.of(context).accentText,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      FushiIcon(
                        FushiIcons.chevronRight,
                        size: 18,
                        color: TwitchPalette.of(context).textSecondary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (selected.isNotEmpty)
              TwitchActiveLanguageChips(
                languages: selected,
                padding: const EdgeInsets.only(top: 10),
                onRemove: (String code) =>
                    unawaited(prefs.toggleFeedLanguage(code)),
                onClearAll: () => unawaited(prefs.clearFeedLanguages()),
              ),
          ],
        ),
        TwitchGroup(
          padded: false,
          children: <Widget>[
            AdaptiveSettingsSegmentedRow<String>(
              title: TwitchText.latencyTitle,
              subtitle: TwitchText.latencyHint,
              segments: <ButtonSegment<String>>[
                for (final String profile in kTwitchLatencyProfiles)
                  ButtonSegment<String>(
                    value: profile,
                    label: Text(TwitchText.latencyLabel(profile)),
                  ),
              ],
              selected: prefs.latencyProfile,
              onChanged: (String value) =>
                  unawaited(prefs.setLatencyProfile(value)),
            ),
          ],
        ),
      ],
    );
  }
}
