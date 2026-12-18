/// The live resolver part of the Twitch settings: the user's endpoint profiles
/// (add, edit, enable, delete) and the routing policy.
///
/// Fushi ships no endpoint. A profile address may embed a private key, so it is
/// typed once, stored in the secure storage only and never shown again: the list
/// shows the scheme and host, and editing leaves the address field empty (empty
/// keeps the stored one). Validation is the same as the native core's
/// (`twitch_endpoint_config.dart`), so a mistake is explained before it is sent.
library;

import 'dart:async';
import 'dart:convert';

import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi/src/media/video/twitch/twitch_endpoint_store.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_session_hub.dart';
import 'package:fushi/src/media/video/twitch/twitch_settings_common.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/components/fushi_inline_notice.dart';
import 'package:fushi/src/utils/components/fushi_material_components.dart';
import 'package:fushi/src/utils/components/fushi_section_title.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/settings_shared.dart'
    show AdaptiveSettingsSwitchRow;
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi_twitch/fushi_twitch.dart' show EndpointHealthStatus;
import 'package:material_ui/material_ui.dart';

/// Parses the headers text area: one `Name: value` per line, names lower-cased.
/// Null when a non-empty line has no name before its colon.
Map<String, String>? parseTwitchHeaderLines(String text) {
  final Map<String, String> out = <String, String>{};
  for (final String line in const LineSplitter().convert(text)) {
    final String clean = line.trim();
    if (clean.isEmpty) continue;
    final int colon = clean.indexOf(':');
    if (colon <= 0) return null;
    final String name = clean.substring(0, colon).trim().toLowerCase();
    if (name.isEmpty) return null;
    out[name] = clean.substring(colon + 1).trim();
  }
  return out;
}

/// The inverse of [parseTwitchHeaderLines], for the editor.
String formatTwitchHeaderLines(Map<String, String> headers) => <String>[
  for (final MapEntry<String, String> entry in headers.entries)
    '${entry.key}: ${entry.value}',
].join('\n');

const Set<TwitchEndpointIssue> _kNameIssues = <TwitchEndpointIssue>{
  TwitchEndpointIssue.nameTooLong,
};
const Set<TwitchEndpointIssue> _kUrlIssues = <TwitchEndpointIssue>{
  TwitchEndpointIssue.urlEmpty,
  TwitchEndpointIssue.urlTooLong,
  TwitchEndpointIssue.urlInvalid,
  TwitchEndpointIssue.urlNotHttps,
  TwitchEndpointIssue.urlHasCredentials,
  TwitchEndpointIssue.urlHasFragment,
  TwitchEndpointIssue.urlQueryWithoutTemplate,
  TwitchEndpointIssue.urlTemplateInHost,
};
const Set<TwitchEndpointIssue> _kHealthIssues = <TwitchEndpointIssue>{
  TwitchEndpointIssue.healthUrlInvalid,
};
const Set<TwitchEndpointIssue> _kTimeoutIssues = <TwitchEndpointIssue>{
  TwitchEndpointIssue.timeoutOutOfRange,
};
const Set<TwitchEndpointIssue> _kPriorityIssues = <TwitchEndpointIssue>{
  TwitchEndpointIssue.priorityOutOfRange,
};
const Set<TwitchEndpointIssue> _kHeaderIssues = <TwitchEndpointIssue>{
  TwitchEndpointIssue.headerNotAllowed,
  TwitchEndpointIssue.headerValueInvalid,
};

/// The sentence of the first issue of [issues] that belongs to [fieldIssues].
String? twitchIssueText(
  List<TwitchEndpointIssue> issues,
  Set<TwitchEndpointIssue> fieldIssues,
) {
  for (final TwitchEndpointIssue issue in issues) {
    if (fieldIssues.contains(issue)) return TwitchText.endpointIssue(issue);
  }
  return null;
}

class TwitchEndpointsSection extends StatefulWidget {
  const TwitchEndpointsSection({required this.hub, super.key});

  final TwitchSessionHub hub;

  @override
  State<TwitchEndpointsSection> createState() => _TwitchEndpointsSectionState();
}

class _TwitchEndpointsSectionState extends State<TwitchEndpointsSection>
    with TwitchActionRunner<TwitchEndpointsSection> {
  final TextEditingController _name = TextEditingController();
  final TextEditingController _url = TextEditingController();
  final TextEditingController _priority = TextEditingController();
  final TextEditingController _timeout = TextEditingController();
  final TextEditingController _health = TextEditingController();
  final TextEditingController _headers = TextEditingController();

  bool _editorOpen = false;

  /// The profile being edited; null while adding.
  TwitchEndpointProfile? _editing;
  bool _enabled = true;
  bool _removeHealth = false;

  /// The profile whose delete is waiting for its confirming tap.
  String? _deleting;

  String? _nameError;
  String? _urlError;
  String? _healthError;
  String? _priorityError;
  String? _timeoutError;
  String? _headersError;
  String? _generalError;

  TwitchSessionHub get _hub => widget.hub;

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    _priority.dispose();
    _timeout.dispose();
    _health.dispose();
    _headers.dispose();
    super.dispose();
  }

  void _clearErrors() {
    _nameError = null;
    _urlError = null;
    _healthError = null;
    _priorityError = null;
    _timeoutError = null;
    _headersError = null;
    _generalError = null;
  }

  void _openEditor(TwitchEndpointProfile? profile) {
    _name.text = profile?.name ?? '';
    // The stored address is never shown again: empty means "keep it".
    _url.clear();
    _health.clear();
    _priority.text = '${profile?.priority ?? kTwitchEndpointDefaultPriority}';
    _timeout.text =
        '${profile?.connectTimeoutMs ?? kTwitchEndpointDefaultTimeoutMs}';
    _headers.text = profile == null
        ? ''
        : formatTwitchHeaderLines(profile.headers);
    setState(() {
      _editing = profile;
      _enabled = profile?.enabled ?? true;
      _removeHealth = false;
      _deleting = null;
      _clearErrors();
      _editorOpen = true;
    });
  }

  void _closeEditor() {
    _url.clear();
    _health.clear();
    setState(() {
      _editorOpen = false;
      _editing = null;
      _clearErrors();
    });
  }

  /// Inserts [token] at the cursor of the address field.
  void _insertPlaceholder(String token) {
    final String text = _url.text;
    final TextSelection selection = _url.selection;
    final int at = selection.isValid
        ? selection.end.clamp(0, text.length)
        : text.length;
    _url.value = TextEditingValue(
      text: text.replaceRange(at, at, token),
      selection: TextSelection.collapsed(offset: at + token.length),
    );
  }

  Future<void> _submit() async {
    final TwitchEndpointStore? store = _hub.endpoints;
    if (store == null) return;
    final TwitchEndpointProfile? existing = _editing;
    final String typedUrl = _url.text.trim();
    final String url = typedUrl.isNotEmpty ? typedUrl : (existing?.url ?? '');
    final String typedHealth = _health.text.trim();
    final String health = _removeHealth
        ? ''
        : (typedHealth.isNotEmpty ? typedHealth : (existing?.healthUrl ?? ''));
    final int? priority = int.tryParse(_priority.text.trim());
    final int? timeout = int.tryParse(_timeout.text.trim());
    final Map<String, String>? headers = parseTwitchHeaderLines(_headers.text);
    final String name = _name.text.trim();
    final List<String> ids = <String>[
      for (final TwitchEndpointProfile p in store.profiles) p.id,
    ];
    final String id =
        existing?.id ??
        twitchUniqueProfileId(
          name.isNotEmpty ? name : (Uri.tryParse(url)?.host ?? ''),
          ids,
        );
    final TwitchEndpointProfile profile = TwitchEndpointProfile(
      id: id,
      url: url,
      name: name,
      priority: priority ?? kTwitchEndpointDefaultPriority,
      enabled: _enabled,
      connectTimeoutMs: timeout ?? kTwitchEndpointDefaultTimeoutMs,
      headers: headers ?? const <String, String>{},
      healthUrl: health,
    );
    final List<TwitchEndpointIssue> issues = validateTwitchEndpointProfile(
      profile,
      otherIds: <String>[
        for (final String other in ids)
          if (other != id) other,
      ],
    );
    setState(() {
      _nameError = twitchIssueText(issues, _kNameIssues);
      _urlError = twitchIssueText(issues, _kUrlIssues);
      _healthError = twitchIssueText(issues, _kHealthIssues);
      _priorityError = priority == null
          ? TwitchText.endpointNumberInvalid
          : twitchIssueText(issues, _kPriorityIssues);
      _timeoutError = timeout == null
          ? TwitchText.endpointNumberInvalid
          : twitchIssueText(issues, _kTimeoutIssues);
      _headersError = headers == null
          ? TwitchText.endpointHeadersInvalid
          : twitchIssueText(issues, _kHeaderIssues);
      final Set<TwitchEndpointIssue> shown = <TwitchEndpointIssue>{
        ..._kNameIssues,
        ..._kUrlIssues,
        ..._kHealthIssues,
        ..._kPriorityIssues,
        ..._kTimeoutIssues,
        ..._kHeaderIssues,
      };
      _generalError = twitchIssueText(<TwitchEndpointIssue>[
        for (final TwitchEndpointIssue issue in issues)
          if (!shown.contains(issue)) issue,
      ], TwitchEndpointIssue.values.toSet());
    });
    final bool hasError =
        _nameError != null ||
        _urlError != null ||
        _healthError != null ||
        _priorityError != null ||
        _timeoutError != null ||
        _headersError != null ||
        _generalError != null;
    if (hasError) return;
    await runAction(
      () => _hub.saveEndpointProfile(profile),
      done: TwitchText.endpointSaved,
    );
    if (mounted && errorText == null) _closeEditor();
  }

  Future<void> _delete(TwitchEndpointProfile profile) async {
    await runAction(
      () => _hub.removeEndpointProfile(profile.id),
      done: TwitchText.endpointDeleted,
    );
    if (mounted) setState(() => _deleting = null);
  }

  @override
  Widget build(BuildContext context) {
    final TwitchEndpointStore? store = _hub.endpoints;
    if (store == null) return const SizedBox.shrink();
    final List<TwitchEndpointProfile> profiles = store.profiles;
    final bool unreadable = store.loadFailed;
    final bool full = profiles.length >= kTwitchMaxEndpointProfiles;
    return Column(
      key: const ValueKey<String>('twitch-endpoints'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const FushiSectionTitle(TwitchText.resolverSection),
        const TwitchHint(TwitchText.resolverHint),
        actionNotice(),
        if (unreadable)
          const Padding(
            padding: EdgeInsets.only(bottom: kTwitchGroupGap),
            child: FushiInlineNotice(
              severity: FushiNoticeSeverity.error,
              message: TwitchText.endpointStorageUnreadable,
            ),
          ),
        if (profiles.isEmpty && !unreadable)
          const TwitchHint(TwitchText.endpointsEmpty),
        for (final TwitchEndpointProfile profile in profiles)
          _profileCard(context, profile, profiles),
        if (_editorOpen)
          _editor(context)
        else
          Align(
            alignment: Alignment.centerLeft,
            child: FushiFilledButton.tonal(
              onPressed: busy || unreadable || full
                  ? null
                  : () => _openEditor(null),
              child: Text(
                full ? TwitchText.endpointLimit : TwitchText.endpointAdd,
              ),
            ),
          ),
        const SizedBox(height: kTwitchGroupGap),
      ],
    );
  }

  EndpointHealthStatus? _healthOf(String id) {
    for (final EndpointHealthStatus status in _hub.health) {
      if (status.id == id) return status;
    }
    return null;
  }

  Widget _profileCard(
    BuildContext context,
    TwitchEndpointProfile profile,
    List<TwitchEndpointProfile> all,
  ) {
    final ThemeData theme = Theme.of(context);
    final bool valid = validateTwitchEndpointProfile(
      profile,
      otherIds: <String>[
        for (final TwitchEndpointProfile other in all)
          if (!identical(other, profile)) other.id,
      ],
    ).isEmpty;
    final String host = twitchRedactEndpointUrl(profile.url);
    final EndpointHealthStatus? health = _healthOf(profile.id);
    final bool confirming = _deleting == profile.id;
    return Padding(
      padding: const EdgeInsets.only(bottom: kTwitchGroupGap),
      child: FushiCard(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Text(profile.label, style: theme.textTheme.titleMedium),
                      if (!profile.enabled)
                        const TwitchPill(TwitchText.endpointDisabledTag),
                      if (health != null)
                        TwitchPill(
                          TwitchText.healthState(health.state),
                          tone: twitchHealthTone(health.state),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Semantics(
                  label: TwitchText.fieldEnabled,
                  child: adaptiveSwitch(
                    context: context,
                    value: profile.enabled,
                    onChanged: busy
                        ? null
                        : (bool enabled) => unawaited(
                            runAction(
                              () => _hub.saveEndpointProfile(
                                profile.copyWith(enabled: enabled),
                              ),
                            ),
                          ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              TwitchText.profileSummary(
                host.isEmpty ? profile.id : host,
                profile.priority,
              ),
              style: theme.textTheme.bodySmall,
            ),
            if (!valid)
              Text(
                TwitchText.endpointNeedsAttention,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                FushiTextButton(
                  onPressed: busy ? null : () => _openEditor(profile),
                  child: const Text(TwitchText.endpointEdit),
                ),
                if (confirming) ...<Widget>[
                  FushiTextButton(
                    destructive: true,
                    onPressed: busy ? null : () => unawaited(_delete(profile)),
                    child: const Text(TwitchText.endpointDeleteConfirm),
                  ),
                  FushiTextButton(
                    onPressed: () => setState(() => _deleting = null),
                    child: const Text(TwitchText.endpointKeep),
                  ),
                ] else
                  FushiTextButton(
                    onPressed: busy
                        ? null
                        : () => setState(() => _deleting = profile.id),
                    child: const Text(TwitchText.endpointDelete),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _editor(BuildContext context) {
    final TwitchEndpointProfile? existing = _editing;
    final String keptHost = existing == null
        ? ''
        : twitchRedactEndpointUrl(existing.url);
    final String currentHealth = existing?.healthUrl ?? '';
    final bool hadHealth = currentHealth.isNotEmpty;
    final String keptHealthHost = hadHealth
        ? twitchRedactEndpointUrl(currentHealth)
        : '';
    final ThemeData theme = Theme.of(context);
    return TwitchGroup(
      children: <Widget>[
        Text(
          existing == null ? TwitchText.endpointAdd : TwitchText.endpointEdit,
          style: theme.textTheme.titleMedium,
        ),
        const SizedBox(height: 4),
        const TwitchHint(TwitchText.endpointUrlHelp),
        FushiTextField(
          controller: _name,
          labelText: TwitchText.fieldName,
          errorText: _nameError,
          autocorrect: false,
        ),
        const SizedBox(height: 8),
        FushiTextField(
          controller: _url,
          labelText: TwitchText.fieldUrl,
          hintText: existing == null
              ? TwitchText.endpointUrlHint
              : TwitchText.endpointKeepAddress(keptHost),
          errorText: _urlError,
          keyboardType: TextInputType.url,
          autocorrect: false,
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Text(
              TwitchText.endpointInsertPlaceholder,
              style: theme.textTheme.labelMedium,
            ),
            FushiActionChip(
              label: TwitchText.placeholderDollar,
              icon: FushiIcons.add,
              onPressed: () => _insertPlaceholder(TwitchText.placeholderDollar),
            ),
            FushiActionChip(
              label: TwitchText.placeholderBrace,
              icon: FushiIcons.add,
              onPressed: () => _insertPlaceholder(TwitchText.placeholderBrace),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: FushiTextField(
                controller: _priority,
                labelText: TwitchText.fieldPriority,
                errorText: _priorityError,
                keyboardType: TextInputType.number,
                autocorrect: false,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FushiTextField(
                controller: _timeout,
                labelText: TwitchText.fieldTimeout,
                errorText: _timeoutError,
                keyboardType: TextInputType.number,
                autocorrect: false,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        FushiTextField(
          controller: _health,
          labelText: TwitchText.fieldHealthUrl,
          hintText: hadHealth && !_removeHealth
              ? TwitchText.endpointKeepAddress(keptHealthHost)
              : null,
          errorText: _healthError,
          keyboardType: TextInputType.url,
          autocorrect: false,
        ),
        if (hadHealth)
          Align(
            alignment: Alignment.centerLeft,
            child: FushiTextButton(
              onPressed: () => setState(() => _removeHealth = !_removeHealth),
              child: Text(
                _removeHealth
                    ? TwitchText.endpointKeepHealth
                    : TwitchText.endpointRemoveHealth,
              ),
            ),
          ),
        const SizedBox(height: 8),
        FushiTextField(
          controller: _headers,
          labelText: TwitchText.fieldHeaders,
          helperText: TwitchText.fieldHeadersHint,
          errorText: _headersError,
          minLines: 2,
          maxLines: 5,
          keyboardType: TextInputType.multiline,
          autocorrect: false,
        ),
        const SizedBox(height: 8),
        Row(
          children: <Widget>[
            const Expanded(child: Text(TwitchText.fieldEnabled)),
            Semantics(
              label: TwitchText.fieldEnabled,
              child: adaptiveSwitch(
                context: context,
                value: _enabled,
                onChanged: (bool value) => setState(() => _enabled = value),
              ),
            ),
          ],
        ),
        if (_generalError != null) ...<Widget>[
          const SizedBox(height: 8),
          FushiInlineNotice(
            severity: FushiNoticeSeverity.error,
            message: _generalError ?? '',
          ),
        ],
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            FushiFilledButton(
              onPressed: busy ? null : () => unawaited(_submit()),
              child: const Text(TwitchText.endpointSave),
            ),
            FushiOutlinedButton(
              onPressed: busy ? null : _closeEditor,
              child: const Text(TwitchText.endpointCancel),
            ),
          ],
        ),
      ],
    );
  }
}

/// The routing policy: which profile goes first, failover, retries, the
/// failure threshold, the cool-down and the periodic health check. Changes are
/// kept as a draft until "Apply routing", so one tap does not reconfigure the
/// native core.
class TwitchRoutingSection extends StatefulWidget {
  const TwitchRoutingSection({required this.hub, super.key});

  final TwitchSessionHub hub;

  @override
  State<TwitchRoutingSection> createState() => _TwitchRoutingSectionState();
}

class _TwitchRoutingSectionState extends State<TwitchRoutingSection>
    with TwitchActionRunner<TwitchRoutingSection> {
  TwitchEndpointPolicy? _draft;

  TwitchSessionHub get _hub => widget.hub;

  static const List<int> _retryPresets = <int>[0, 1, 2, 3, 5];
  static const List<int> _thresholdPresets = <int>[1, 2, 3, 5, 10];
  static const List<int> _cooldownPresets = <int>[
    10000,
    30000,
    60000,
    300000,
    900000,
  ];
  static const List<int> _healthPresets = <int>[0, 15000, 30000, 60000, 300000];

  void _update(TwitchEndpointPolicy next) => setState(() => _draft = next);

  Future<void> _apply(TwitchEndpointPolicy policy) => runAction(() async {
    await _hub.savePolicy(policy);
    if (mounted) setState(() => _draft = null);
  }, done: TwitchText.policySaved);

  Widget _numbers({
    required String title,
    required List<int> presets,
    required int current,
    required String Function(int) label,
    required ValueChanged<int> onSelected,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(title, style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 8),
          TwitchChoiceChips<int>(
            choices: <(int, String)>[
              for (final int value in twitchPresetsWith(presets, current))
                (value, label(value)),
            ],
            selected: current,
            onSelected: onSelected,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final TwitchPrefsStore? prefs = _hub.prefs;
    final TwitchEndpointStore? store = _hub.endpoints;
    if (prefs == null || store == null) return const SizedBox.shrink();
    final TwitchEndpointPolicy policy = _draft ?? prefs.policy;
    final List<TwitchEndpointProfile> profiles = twitchApplicableProfiles(
      store.profiles,
    );
    final bool known = profiles.any(
      (TwitchEndpointProfile p) => p.id == policy.selectedProfile,
    );
    final String selected = known ? (policy.selectedProfile ?? '') : '';
    final bool dirty = _draft != null;
    return Column(
      key: const ValueKey<String>('twitch-routing'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const FushiSectionTitle(TwitchText.policySection),
        actionNotice(),
        TwitchGroup(
          padded: false,
          children: <Widget>[
            AdaptiveSettingsSwitchRow(
              title: TwitchText.policyAutoFailover,
              subtitle: TwitchText.policyAutoFailoverHint,
              value: policy.autoFailover,
              onChanged: (bool value) =>
                  _update(policy.copyWith(autoFailover: value)),
            ),
          ],
        ),
        TwitchGroup(
          children: <Widget>[
            if (profiles.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      TwitchText.policySelected,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    TwitchChoiceChips<String>(
                      choices: <(String, String)>[
                        ('', TwitchText.policyByPriority),
                        for (final TwitchEndpointProfile p in profiles)
                          (p.id, p.label),
                      ],
                      selected: selected,
                      onSelected: (String id) => _update(
                        id.isEmpty
                            ? policy.copyWith(clearSelectedProfile: true)
                            : policy.copyWith(selectedProfile: id),
                      ),
                    ),
                  ],
                ),
              ),
            _numbers(
              title: TwitchText.policyRetries,
              presets: _retryPresets,
              current: policy.maxRetries,
              label: (int n) => '$n',
              onSelected: (int n) => _update(policy.copyWith(maxRetries: n)),
            ),
            _numbers(
              title: TwitchText.policyFailureThreshold,
              presets: _thresholdPresets,
              current: policy.failureThreshold,
              label: (int n) => '$n',
              onSelected: (int n) =>
                  _update(policy.copyWith(failureThreshold: n)),
            ),
            _numbers(
              title: TwitchText.policyCooldown,
              presets: _cooldownPresets,
              current: policy.cooldownMs,
              label: TwitchText.durationLabel,
              onSelected: (int ms) => _update(policy.copyWith(cooldownMs: ms)),
            ),
            _numbers(
              title: TwitchText.policyHealthInterval,
              presets: _healthPresets,
              current: policy.healthIntervalMs,
              label: TwitchText.healthIntervalLabel,
              onSelected: (int ms) =>
                  _update(policy.copyWith(healthIntervalMs: ms)),
            ),
            const TwitchHint(TwitchText.policyHealthIntervalHint, bottom: 0),
          ],
        ),
        if (dirty) const TwitchHint(TwitchText.policyDirty),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            FushiFilledButton(
              onPressed: busy || !dirty
                  ? null
                  : () => unawaited(_apply(policy)),
              child: const Text(TwitchText.policyApply),
            ),
            if (dirty)
              FushiOutlinedButton(
                onPressed: busy ? null : () => setState(() => _draft = null),
                child: const Text(TwitchText.policyReset),
              ),
          ],
        ),
        const SizedBox(height: kTwitchGroupGap),
      ],
    );
  }
}
