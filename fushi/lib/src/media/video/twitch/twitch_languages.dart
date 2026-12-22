/// Broadcast languages offered by the Twitch feed filter.
///
/// The selection is the user's own and **independent from the app language and
/// from the language being learned**: it only narrows what the Twitch feed
/// lists. It is applied server-side to the live listing
/// (`TwitchClient.streams(languages: ...)`) and client-side to the followed
/// channels (`TwitchClient.followedStreams` has no language parameter).
///
/// An empty selection means "all languages" (also the first-run default, since
/// Helix cannot reproduce Twitch's personalized "recommended languages").
/// Codes match Twitch Helix's `language` / `broadcaster_language` values:
/// ISO 639-1 two-letter codes plus `zh-hk`, `asl`, and `other`.
library;

/// One broadcast language supported by Twitch's stream language filter.
final class TwitchLanguage {
  const TwitchLanguage(this.code, this.name, [this.nativeName = '']);

  /// Helix language code (`en`, `pt`, `zh-hk`, `asl`, `other`, ...).
  final String code;

  /// English display name (matches `TwitchText`'s English-only convention).
  final String name;

  /// Endonym shown subtly in the language picker and included in search.
  final String nativeName;
}

/// The full set of Twitch broadcast languages in alphabetical order by English
/// name, with `Other` pinned at the bottom (matching Twitch's language filter).
const List<TwitchLanguage> kTwitchFeedLanguages = <TwitchLanguage>[
  TwitchLanguage('asl', 'American Sign Language'),
  TwitchLanguage('ar', 'Arabic', 'العربية'),
  TwitchLanguage('bg', 'Bulgarian', 'Български'),
  TwitchLanguage('ca', 'Catalan', 'Català'),
  TwitchLanguage('zh', 'Chinese', '中文'),
  TwitchLanguage('zh-hk', 'Chinese (Hong Kong)', '中文 (香港)'),
  TwitchLanguage('cs', 'Czech', 'Čeština'),
  TwitchLanguage('da', 'Danish', 'Dansk'),
  TwitchLanguage('nl', 'Dutch', 'Nederlands'),
  TwitchLanguage('en', 'English'),
  TwitchLanguage('fi', 'Finnish', 'Suomi'),
  TwitchLanguage('fr', 'French', 'Français'),
  TwitchLanguage('de', 'German', 'Deutsch'),
  TwitchLanguage('el', 'Greek', 'Ελληνικά'),
  TwitchLanguage('hi', 'Hindi', 'हिन्दी'),
  TwitchLanguage('hu', 'Hungarian', 'Magyar'),
  TwitchLanguage('id', 'Indonesian', 'Bahasa Indonesia'),
  TwitchLanguage('it', 'Italian', 'Italiano'),
  TwitchLanguage('ja', 'Japanese', '日本語'),
  TwitchLanguage('ko', 'Korean', '한국어'),
  TwitchLanguage('ms', 'Malay', 'Bahasa Melayu'),
  TwitchLanguage('no', 'Norwegian', 'Norsk'),
  TwitchLanguage('pl', 'Polish', 'Polski'),
  TwitchLanguage('pt', 'Portuguese', 'Português'),
  TwitchLanguage('ro', 'Romanian', 'Română'),
  TwitchLanguage('ru', 'Russian', 'Русский'),
  TwitchLanguage('sk', 'Slovak', 'Slovenčina'),
  TwitchLanguage('es', 'Spanish', 'Español'),
  TwitchLanguage('sv', 'Swedish', 'Svenska'),
  TwitchLanguage('tl', 'Tagalog'),
  TwitchLanguage('th', 'Thai', 'ไทย'),
  TwitchLanguage('tr', 'Turkish', 'Türkçe'),
  TwitchLanguage('uk', 'Ukrainian', 'Українська'),
  TwitchLanguage('vi', 'Vietnamese', 'Tiếng Việt'),
  TwitchLanguage('other', 'Other'),
];

/// Helix accepts at most this many language codes in one request.
const int kTwitchMaxFeedLanguages = 100;

String _canonicalCode(String code) =>
    code.trim().toLowerCase().replaceAll('_', '-');

/// Looks up a [TwitchLanguage] by Helix [code], or null when unknown.
TwitchLanguage? twitchLanguageByCode(String code) {
  final String key = _canonicalCode(code);
  for (final TwitchLanguage language in kTwitchFeedLanguages) {
    if (language.code == key) return language;
  }
  return null;
}

/// Keeps the known codes only, lower-cased, without duplicates, in catalog
/// order (so the stored value does not depend on tap order), and capped at
/// [kTwitchMaxFeedLanguages].
List<String> normalizeTwitchLanguages(Iterable<String> codes) {
  final Set<String> wanted = <String>{
    for (final String code in codes) _canonicalCode(code),
  };
  final List<String> result = <String>[];
  for (final TwitchLanguage language in kTwitchFeedLanguages) {
    if (wanted.contains(language.code)) {
      result.add(language.code);
      if (result.length >= kTwitchMaxFeedLanguages) break;
    }
  }
  return List<String>.unmodifiable(result);
}

/// The English name of [code], or the code itself when it is not offered.
String twitchLanguageName(String code) =>
    twitchLanguageByCode(code)?.name ?? code;

/// Whether [language] matches the user's [query] (English name, native name,
/// or Helix code, case-insensitive).
bool twitchLanguageMatchesQuery(TwitchLanguage language, String query) {
  final String needle = query.trim().toLowerCase();
  if (needle.isEmpty) return true;
  if (language.name.toLowerCase().contains(needle)) return true;
  if (language.code.contains(needle)) return true;
  if (language.nativeName.isNotEmpty &&
      language.nativeName.toLowerCase().contains(needle)) {
    return true;
  }
  return false;
}

/// Compact summary for the feed header and settings row:
/// `"All languages"`, `"English"`, `"English, Portuguese"`, or
/// `"English, Portuguese +2"`.
String twitchLanguageFilterSummary(Iterable<String> selected) {
  final List<String> names = <String>[];
  final Set<String> seen = <String>{};
  for (final String raw in selected) {
    final String key = _canonicalCode(raw);
    if (key.isEmpty || !seen.add(key)) continue;
    names.add(twitchLanguageName(key));
  }
  if (names.isEmpty) return 'All languages';
  if (names.length == 1) return names.first;
  if (names.length == 2) return '${names[0]}, ${names[1]}';
  return '${names[0]}, ${names[1]} +${names.length - 2}';
}

/// Whether a stream broadcasting in [streamLanguage] passes the [selected]
/// languages.
///
/// An empty selection allows everything. Otherwise an exact match passes
/// (including `zh-hk`, `asl`, and `other`), and a selected base language code
/// (without `-`, such as `zh`) also matches regional variants like `zh-hk`.
bool twitchLanguageAllowed(Iterable<String> selected, String streamLanguage) {
  if (selected.isEmpty) return true;
  final String normalized = _canonicalCode(streamLanguage);
  if (normalized.isEmpty) return false;
  final String primary = normalized.split('-').first;
  for (final String raw in selected) {
    final String code = _canonicalCode(raw);
    if (code.isEmpty) continue;
    if (code == normalized) return true;
    if (!code.contains('-') && code == primary) return true;
  }
  return false;
}
