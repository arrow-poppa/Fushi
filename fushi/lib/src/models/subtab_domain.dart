/// Main navigation tabs that expose configurable sub-tabs.
///
/// Kept in a zero-import file so `PreferencesRepository` and `AppModel` can
/// persist sub-tab preferences without importing UI shell/page files.
enum SubtabDomain {
  books,
  manga,
  video,
  music,
  games,
  browse,
  web;

  String get prefId => name;
}

/// Persisted preference tokens for configurable default sub-tabs.
const String kSubtabModeLastUsed = 'last_used';
const String kSubtabGroupLibrary = 'library';
const String kSubtabGroupStremio = 'stremio';
const String kSubtabGroupTwitch = 'twitch';
const String kSubtabGroupOnline = 'online';

const String kSubtabBrowseDiscover = 'discover';
const String kSubtabBrowseSources = 'sources';
const String kSubtabBrowseDownloads = 'downloads';

const String kSubtabGameStream = 'stream';
const String kSubtabGameTexthooker = 'texthooker';

const String kSubtabWebBrowse = 'browse';
const String kSubtabWebExtension = 'browserExtension';
