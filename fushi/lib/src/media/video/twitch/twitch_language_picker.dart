/// Twitch-style language filter controls: header trigger pill, removable active
/// filter chips, and the searchable multi-select language picker sheet.
///
/// Uses Fushi design-system primitives (`material_ui`, `FushiIcons`,
/// `adaptiveModalSheet`, `FushiPlainButton`, `FushiFilledButton`,
/// `FushiOutlinedButton`, `FushiTextFieldControl`) styled with [TwitchPalette].
/// Imports Twitch leaves and `src/utils` only so both the feed and settings can
/// share it without creating an import cycle.
library;

import 'package:fushi/src/media/video/twitch/twitch_languages.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/utils/adaptive/adaptive_widgets.dart';
import 'package:fushi/src/utils/components/fushi_press_scale.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_inputs.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:material_ui/material_ui.dart';

/// Opens the Twitch-style language filter sheet and invokes [onApply] if the
/// user confirms their selection.
Future<List<String>?> showTwitchLanguagePicker(
  BuildContext context, {
  required List<String> selected,
  ValueChanged<List<String>>? onApply,
}) async {
  final List<String>? result = await adaptiveModalSheet<List<String>>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    md3Theme: twitchThemeOf(context),
    builder: (BuildContext sheetContext) => TwitchThemeScope(
      child: TwitchLanguagePickerSheet(
        initialSelected: selected,
        onApply: (List<String> next) => Navigator.of(sheetContext).pop(next),
        onClose: () => Navigator.of(sheetContext).pop(),
      ),
    ),
  );
  if (result != null) {
    onApply?.call(result);
  }
  return result;
}

/// Compact Twitch-style filter button shown in the feed header.
class TwitchLanguageFilterButton extends StatelessWidget {
  const TwitchLanguageFilterButton({
    required this.selected,
    required this.onPressed,
    super.key,
  });

  final List<String> selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final bool active = selected.isNotEmpty;
    final String summary = twitchLanguageFilterSummary(selected);
    final Color foreground = active ? palette.accentText : palette.textPrimary;

    return FushiPressScale(
      child: Semantics(
        button: true,
        label: '${TwitchText.feedLanguagesButton}: $summary',
        child: FushiPlainButton(
          key: const ValueKey<String>('twitch-language-filter-button'),
          onPressed: onPressed,
          borderRadius: BorderRadius.circular(18),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: active ? palette.accentSubtle : palette.surfaceElevated,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: active ? palette.accent : palette.border,
              ),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 196),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    FushiIcon(FushiIcons.language, size: 15, color: foreground),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        summary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: foreground,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    FushiIcon(
                      FushiIcons.expandMore,
                      size: 16,
                      color: active
                          ? palette.accentText
                          : palette.textSecondary,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Removable Twitch-style pill chips for active language filters.
class TwitchActiveLanguageChips extends StatelessWidget {
  const TwitchActiveLanguageChips({
    required this.languages,
    required this.onRemove,
    this.onClearAll,
    this.padding = const EdgeInsets.fromLTRB(15, 6, 15, 2),
    super.key,
  });

  final List<String> languages;
  final ValueChanged<String> onRemove;
  final VoidCallback? onClearAll;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    if (languages.isEmpty) return const SizedBox.shrink();
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    return SingleChildScrollView(
      key: const ValueKey<String>('twitch-active-language-chips'),
      scrollDirection: Axis.horizontal,
      padding: padding,
      child: Row(
        children: <Widget>[
          for (final String code in languages)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: _ActiveLanguagePill(
                code: code,
                label: twitchLanguageName(code),
                onRemove: () => onRemove(code),
              ),
            ),
          if (languages.length >= 2 && onClearAll != null)
            FushiPlainButton(
              key: const ValueKey<String>('twitch-active-lang-clear-all'),
              onPressed: onClearAll,
              borderRadius: BorderRadius.circular(16),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                child: Text(
                  TwitchText.feedLanguagesClearAll,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: palette.textSecondary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ActiveLanguagePill extends StatelessWidget {
  const _ActiveLanguagePill({
    required this.code,
    required this.label,
    required this.onRemove,
  });

  final String code;
  final String label;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    return FushiPressScale(
      child: Semantics(
        button: true,
        label: TwitchText.feedLanguagesRemoveTooltip(label),
        child: FushiPlainButton(
          key: ValueKey<String>('twitch-active-lang-$code'),
          onPressed: onRemove,
          borderRadius: BorderRadius.circular(16),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: palette.accentSubtle,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: palette.accent),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 7, 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    label,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: palette.accentText,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 4),
                  FushiIcon(
                    FushiIcons.close,
                    size: 14,
                    color: palette.accentText,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Searchable multi-select language filter sheet modeled on Twitch's filter UI.
///
/// Selected languages are pinned above the alphabetical list. Uses explicit
/// Clear and Apply actions so multi-selecting several languages triggers a
/// single Helix refresh rather than intermediate requests on each tap.
class TwitchLanguagePickerSheet extends StatefulWidget {
  const TwitchLanguagePickerSheet({
    required this.initialSelected,
    required this.onApply,
    this.onClose,
    super.key,
  });

  final List<String> initialSelected;
  final ValueChanged<List<String>> onApply;
  final VoidCallback? onClose;

  @override
  State<TwitchLanguagePickerSheet> createState() =>
      _TwitchLanguagePickerSheetState();
}

class _TwitchLanguagePickerSheetState extends State<TwitchLanguagePickerSheet> {
  final TextEditingController _search = TextEditingController();
  late final Set<String> _draft = normalizeTwitchLanguages(
    widget.initialSelected,
  ).toSet();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _toggle(String code) {
    setState(() {
      if (!_draft.remove(code) && _draft.length < kTwitchMaxFeedLanguages) {
        _draft.add(code);
      }
    });
  }

  void _clear() {
    if (_draft.isEmpty) return;
    setState(() => _draft.clear());
  }

  void _apply() {
    widget.onApply(normalizeTwitchLanguages(_draft));
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final double bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final double maxSheetHeight = (MediaQuery.sizeOf(context).height * 0.78)
        .clamp(320.0, 640.0);

    final List<TwitchLanguage> matching = <TwitchLanguage>[
      for (final TwitchLanguage language in kTwitchFeedLanguages)
        if (twitchLanguageMatchesQuery(language, _query)) language,
    ];
    final List<TwitchLanguage> pinned = <TwitchLanguage>[
      for (final TwitchLanguage language in matching)
        if (_draft.contains(language.code)) language,
    ];
    final List<TwitchLanguage> remaining = <TwitchLanguage>[
      for (final TwitchLanguage language in matching)
        if (!_draft.contains(language.code)) language,
    ];
    final String trimmedQuery = _query.trim().toLowerCase();
    final bool showAllRow =
        trimmedQuery.isEmpty ||
        TwitchText.feedLanguagesAll.toLowerCase().contains(trimmedQuery);

    return Material(
      key: const ValueKey<String>('twitch-language-sheet'),
      color: palette.surface,
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxSheetHeight),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 8, 8),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Row(
                        children: <Widget>[
                          Flexible(
                            child: Text(
                              TwitchText.feedLanguagesSheetTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleMedium?.copyWith(
                                color: palette.textPrimary,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          if (_draft.isNotEmpty) ...<Widget>[
                            const SizedBox(width: 8),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: palette.accentSubtle,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                child: Text(
                                  TwitchText.feedLanguagesSelectedCount(
                                    _draft.length,
                                  ),
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: palette.accentText,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (widget.onClose != null)
                      FushiIconButtonControl(
                        tooltip: TwitchText.feedLanguagesClose,
                        onPressed: widget.onClose,
                        icon: FushiIcon(
                          FushiIcons.close,
                          color: palette.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: FushiTextFieldControl(
                  key: const ValueKey<String>('twitch-language-search'),
                  controller: _search,
                  textInputAction: TextInputAction.search,
                  onChanged: (String value) => setState(() => _query = value),
                  decoration: InputDecoration(
                    hintText: TwitchText.feedLanguagesSearchHint,
                    isDense: true,
                    prefixIcon: FushiIcon(
                      FushiIcons.search,
                      size: 18,
                      color: palette.textSecondary,
                    ),
                    suffixIcon: _query.isEmpty
                        ? null
                        : FushiIconButtonControl(
                            tooltip: TwitchText.feedLanguagesClear,
                            onPressed: () {
                              _search.clear();
                              setState(() => _query = '');
                            },
                            icon: FushiIcon(
                              FushiIcons.close,
                              size: 18,
                              color: palette.textSecondary,
                            ),
                          ),
                  ),
                ),
              ),
              ColoredBox(
                color: palette.border,
                child: const SizedBox(height: 1),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  children: <Widget>[
                    if (showAllRow)
                      _AllLanguagesRow(
                        selected: _draft.isEmpty,
                        onPressed: _clear,
                      ),
                    if (pinned.isNotEmpty) ...<Widget>[
                      _SectionHeading(
                        key: const ValueKey<String>(
                          'twitch-language-selected-section',
                        ),
                        label: TwitchText.feedLanguagesSelectedHeading,
                      ),
                      for (final TwitchLanguage language in pinned)
                        _LanguageCheckboxRow(
                          language: language,
                          selected: true,
                          onTap: () => _toggle(language.code),
                        ),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 4,
                        ),
                        child: ColoredBox(
                          color: palette.border,
                          child: const SizedBox(height: 1),
                        ),
                      ),
                    ],
                    if (remaining.isNotEmpty) ...<Widget>[
                      if (pinned.isNotEmpty)
                        const _SectionHeading(
                          label: TwitchText.feedLanguagesListHeading,
                        ),
                      for (final TwitchLanguage language in remaining)
                        _LanguageCheckboxRow(
                          language: language,
                          selected: false,
                          onTap: () => _toggle(language.code),
                        ),
                    ],
                    if (!showAllRow && pinned.isEmpty && remaining.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 28,
                        ),
                        child: Center(
                          child: Text(
                            TwitchText.feedLanguagesNoMatch,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: palette.textSecondary,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              ColoredBox(
                color: palette.border,
                child: const SizedBox(height: 1),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: FushiOutlinedButton(
                        key: const ValueKey<String>('twitch-language-clear'),
                        onPressed: _draft.isEmpty ? null : _clear,
                        child: const Text(TwitchText.feedLanguagesClear),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: FushiFilledButton(
                        key: const ValueKey<String>('twitch-language-apply'),
                        onPressed: _apply,
                        child: const Text(TwitchText.feedLanguagesApply),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({required this.label, super.key});

  final String label;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Text(
        label.toUpperCase(),
        style: theme.textTheme.labelSmall?.copyWith(
          color: palette.textSecondary,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.7,
        ),
      ),
    );
  }
}

class _AllLanguagesRow extends StatelessWidget {
  const _AllLanguagesRow({required this.selected, required this.onPressed});

  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    return Semantics(
      selected: selected,
      button: true,
      child: FushiPlainButton(
        key: const ValueKey<String>('twitch-language-all'),
        onPressed: onPressed,
        borderRadius: BorderRadius.zero,
        child: ColoredBox(
          color: selected ? palette.accentSubtle : Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            child: Row(
              children: <Widget>[
                FushiIcon(
                  FushiIcons.globe,
                  size: 20,
                  color: selected ? palette.accentText : palette.textSecondary,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    TwitchText.feedLanguagesAll,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      color: selected
                          ? palette.accentText
                          : palette.textPrimary,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
                if (selected)
                  FushiIcon(
                    FushiIcons.check,
                    size: 18,
                    color: palette.accentText,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LanguageCheckboxRow extends StatelessWidget {
  const _LanguageCheckboxRow({
    required this.language,
    required this.selected,
    required this.onTap,
  });

  final TwitchLanguage language;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TwitchPalette palette = TwitchPalette.of(context);
    final bool hasNative =
        language.nativeName.isNotEmpty && language.nativeName != language.name;
    return Semantics(
      checked: selected,
      button: true,
      child: FushiPlainButton(
        key: ValueKey<String>('twitch-language-row-${language.code}'),
        onPressed: onTap,
        borderRadius: BorderRadius.zero,
        child: ColoredBox(
          color: selected ? palette.accentSubtle : Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: <Widget>[
                _TwitchCheckBox(selected: selected),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        language.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: palette.textPrimary,
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                        ),
                      ),
                      if (hasNative)
                        Text(
                          language.nativeName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: palette.textSecondary,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  language.code,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: selected
                        ? palette.accentText
                        : palette.textSecondary,
                    fontWeight: FontWeight.w600,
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

class _TwitchCheckBox extends StatelessWidget {
  const _TwitchCheckBox({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    final TwitchPalette palette = TwitchPalette.of(context);
    return SizedBox.square(
      dimension: 20,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: selected ? palette.accent : Colors.transparent,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: selected ? palette.accent : palette.textSecondary,
            width: 1.6,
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
    );
  }
}
