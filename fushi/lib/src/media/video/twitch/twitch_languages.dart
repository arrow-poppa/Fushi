/// Languages offered as quick toggles in the Twitch feed.
///
/// The selection is the user's own and **independent from the app language and
/// from the language being learned**: it only narrows what the Twitch feed
/// lists. It is applied server-side to the live listing
/// (`TwitchClient.streams(languages: ...)`) and client-side to the followed
/// channels (`TwitchClient.followedStreams` has no language parameter).
///
/// An empty selection means "all languages". The codes are Helix `language`
/// codes: ISO 639-1 two-letter codes, or `other`.
library;

/// One language of the feed filter.
final class TwitchLanguage {
  const TwitchLanguage(this.code, this.name);

  /// Helix language code (`en`, `fr`, ..., `other`).
  final String code;

  /// English name, for tooltips and accessibility labels.
  final String name;
}

/// The languages the feed offers, in display order: the quick toggles first.
const List<TwitchLanguage> kTwitchFeedLanguages = <TwitchLanguage>[
  TwitchLanguage('en', 'English'),
  TwitchLanguage('fr', 'French'),
  TwitchLanguage('de', 'German'),
  TwitchLanguage('es', 'Spanish'),
  TwitchLanguage('it', 'Italian'),
  TwitchLanguage('pt', 'Portuguese'),
  TwitchLanguage('ru', 'Russian'),
  TwitchLanguage('ja', 'Japanese'),
  TwitchLanguage('el', 'Greek'),
  TwitchLanguage('ko', 'Korean'),
  TwitchLanguage('zh', 'Chinese'),
  TwitchLanguage('ar', 'Arabic'),
  TwitchLanguage('tr', 'Turkish'),
  TwitchLanguage('pl', 'Polish'),
  TwitchLanguage('nl', 'Dutch'),
  TwitchLanguage('sv', 'Swedish'),
  TwitchLanguage('uk', 'Ukrainian'),
  TwitchLanguage('other', 'Other'),
];

/// Helix accepts at most this many language codes in one request.
const int kTwitchMaxFeedLanguages = 100;

/// Keeps the known codes only, lower-cased, without duplicates and in catalog
/// order (so the stored value does not depend on the order of the taps).
List<String> normalizeTwitchLanguages(Iterable<String> codes) {
  final Set<String> wanted = <String>{
    for (final String code in codes) code.trim().toLowerCase(),
  };
  return List<String>.unmodifiable(<String>[
    for (final TwitchLanguage language in kTwitchFeedLanguages)
      if (wanted.contains(language.code)) language.code,
  ]);
}

/// The English name of [code], or the code itself when it is not offered.
String twitchLanguageName(String code) {
  final String key = code.trim().toLowerCase();
  for (final TwitchLanguage language in kTwitchFeedLanguages) {
    if (language.code == key) return language.name;
  }
  return code;
}

/// Whether a stream broadcasting in [streamLanguage] passes the [selected]
/// languages. An empty selection allows everything; otherwise the primary
/// subtag decides, so `zh` also matches `zh-hk`.
bool twitchLanguageAllowed(Iterable<String> selected, String streamLanguage) {
  if (selected.isEmpty) return true;
  final String primary = streamLanguage.trim().toLowerCase().split('-').first;
  if (primary.isEmpty) return false;
  for (final String code in selected) {
    if (code == primary) return true;
  }
  return false;
}
