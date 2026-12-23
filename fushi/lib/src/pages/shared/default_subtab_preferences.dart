import 'package:fushi/src/media/video/video_library_section.dart';
import 'package:fushi/src/pages/implementations/browse_page.dart'
    show BrowseTab;
import 'package:fushi/src/pages/implementations/game_shared.dart'
    show GameSection, gameSectionGroupOf;
import 'package:fushi/src/pages/implementations/game_stream_client_page.dart'
    show GameStreamClientSection;
import 'package:fushi/src/pages/implementations/media_library_shell.dart'
    show LibrarySectionGroup, MediaLibraryViewKind, librarySectionGroupOf;
import 'package:fushi/src/pages/implementations/music/music_library_page.dart'
    show MusicLibrarySection, musicLibrarySectionGroupOf;
import 'package:fushi/src/models/subtab_domain.dart';
import 'package:fushi/src/pages/implementations/web_hub_page.dart'
    show WebHubSection;

export 'package:fushi/src/models/subtab_domain.dart';

/// Resolves the initial [MediaLibraryViewKind] for Books or Manga.
/// Never returns [MediaLibraryViewKind.sources] (temporary import screen).
MediaLibraryViewKind resolveMediaLibraryInitialView({
  required List<MediaLibraryViewKind> available,
  required String? defaultMode,
  required String? lastUsed,
  MediaLibraryViewKind fallback = MediaLibraryViewKind.library,
}) {
  if (available.isEmpty) return fallback;
  final List<MediaLibraryViewKind> selectable = <MediaLibraryViewKind>[
    for (final MediaLibraryViewKind kind in available)
      if (kind != MediaLibraryViewKind.sources) kind,
  ];
  final MediaLibraryViewKind safeFallback = selectable.contains(fallback)
      ? fallback
      : (selectable.isNotEmpty ? selectable.first : available.first);

  final String? mode = _nonEmpty(defaultMode);
  if (mode == null) return safeFallback;

  if (mode == kSubtabModeLastUsed) {
    final String? last = _nonEmpty(lastUsed);
    if (last != null) {
      final MediaLibraryViewKind? parsed = _tryParseByName(
        MediaLibraryViewKind.values,
        last,
      );
      if (parsed != null &&
          parsed != MediaLibraryViewKind.sources &&
          selectable.contains(parsed)) {
        return parsed;
      }
      if (last == kSubtabGroupOnline) {
        final MediaLibraryViewKind? firstOnline = _firstMediaViewInGroup(
          selectable,
          LibrarySectionGroup.online,
        );
        if (firstOnline != null) return firstOnline;
      }
    }
    return safeFallback;
  }

  if (mode == kSubtabGroupLibrary) {
    return _firstMediaViewInGroup(selectable, LibrarySectionGroup.library) ??
        safeFallback;
  }
  if (mode == kSubtabGroupOnline) {
    return _firstMediaViewInGroup(selectable, LibrarySectionGroup.online) ??
        safeFallback;
  }
  final MediaLibraryViewKind? exact = _tryParseByName(
    MediaLibraryViewKind.values,
    mode,
  );
  if (exact != null &&
      exact != MediaLibraryViewKind.sources &&
      selectable.contains(exact)) {
    return exact;
  }
  return safeFallback;
}

/// Resolves the initial [VideoLibrarySection].
/// Never returns [VideoLibrarySection.sources] (temporary import screen).
VideoLibrarySection resolveVideoInitialSection({
  required List<VideoLibrarySection> available,
  required String? defaultMode,
  required String? lastUsed,
}) {
  final List<VideoLibrarySection> selectable = <VideoLibrarySection>[
    for (final VideoLibrarySection section in available)
      if (section != VideoLibrarySection.sources) section,
  ];
  final VideoLibrarySection fallback =
      selectable.contains(VideoLibrarySection.home)
      ? VideoLibrarySection.home
      : (selectable.isNotEmpty ? selectable.first : VideoLibrarySection.home);

  final String? mode = _nonEmpty(defaultMode);
  if (mode == null) return fallback;

  if (mode == kSubtabModeLastUsed) {
    final String? last = _nonEmpty(lastUsed);
    if (last != null) {
      final VideoLibrarySection? parsed = _tryParseByName(
        VideoLibrarySection.values,
        last,
      );
      if (parsed != null &&
          parsed != VideoLibrarySection.sources &&
          selectable.contains(parsed)) {
        return parsed;
      }
      if (last == kSubtabGroupOnline) {
        final VideoLibrarySection? firstOnline = _firstVideoInGroup(
          selectable,
          LibrarySectionGroup.online,
        );
        if (firstOnline != null) return firstOnline;
      }
    }
    return fallback;
  }

  if (mode == kSubtabGroupLibrary) {
    return selectable.contains(VideoLibrarySection.home)
        ? VideoLibrarySection.home
        : (_firstVideoInGroup(selectable, LibrarySectionGroup.library) ??
              fallback);
  }
  if (mode == kSubtabGroupStremio) {
    return selectable.contains(VideoLibrarySection.stremio)
        ? VideoLibrarySection.stremio
        : fallback;
  }
  if (mode == kSubtabGroupTwitch) {
    return selectable.contains(VideoLibrarySection.twitch)
        ? VideoLibrarySection.twitch
        : fallback;
  }
  if (mode == kSubtabGroupOnline) {
    return _firstVideoInGroup(selectable, LibrarySectionGroup.online) ??
        fallback;
  }
  final VideoLibrarySection? exact = _tryParseByName(
    VideoLibrarySection.values,
    mode,
  );
  if (exact != null &&
      exact != VideoLibrarySection.sources &&
      selectable.contains(exact)) {
    return exact;
  }
  return fallback;
}

/// Resolves the initial [MusicLibrarySection].
MusicLibrarySection resolveMusicInitialSection({
  required List<MusicLibrarySection> available,
  required String? defaultMode,
  required String? lastUsed,
}) {
  final MusicLibrarySection fallback =
      available.contains(MusicLibrarySection.albums)
      ? MusicLibrarySection.albums
      : (available.isNotEmpty ? available.first : MusicLibrarySection.albums);

  final String? mode = _nonEmpty(defaultMode);
  if (mode == null) return fallback;

  if (mode == kSubtabModeLastUsed) {
    final String? last = _nonEmpty(lastUsed);
    if (last != null) {
      final MusicLibrarySection? parsed = _tryParseByName(
        MusicLibrarySection.values,
        last,
      );
      if (parsed != null && available.contains(parsed)) {
        return parsed;
      }
      // If `recommend` was last used before plugins loaded asynchronously,
      // land on `sources` (or `albums` if unavailable) until sources reload.
      if (parsed == MusicLibrarySection.recommend) {
        return _firstMusicInGroup(available, LibrarySectionGroup.online) ??
            fallback;
      }
    }
    return fallback;
  }

  if (mode == kSubtabGroupLibrary) {
    return available.contains(MusicLibrarySection.albums)
        ? MusicLibrarySection.albums
        : (_firstMusicInGroup(available, LibrarySectionGroup.library) ??
              fallback);
  }
  if (mode == kSubtabGroupOnline) {
    return _firstMusicInGroup(available, LibrarySectionGroup.online) ??
        fallback;
  }
  final MusicLibrarySection? exact = _tryParseByName(
    MusicLibrarySection.values,
    mode,
  );
  if (exact != null && available.contains(exact)) return exact;
  return fallback;
}

/// Whether `MusicLibraryPage` should switch to [MusicLibrarySection.recommend]
/// once online plugins finish loading asynchronously after initial mount.
bool shouldAdoptAsyncMusicRecommend({
  required String? defaultMode,
  required String? lastUsed,
  required bool hasRecommend,
  required bool userHasSwitched,
}) {
  if (!hasRecommend || userHasSwitched) return false;
  return _nonEmpty(defaultMode) == kSubtabModeLastUsed &&
      _nonEmpty(lastUsed) == MusicLibrarySection.recommend.name;
}

/// Resolves the initial [GameSection] for Windows Games library.
/// Never returns [GameSection.importGames] or [GameSection.diagnostics].
GameSection resolveGameInitialSection({
  required List<GameSection> available,
  required String? defaultMode,
  required String? lastUsed,
}) {
  final List<GameSection> selectable = <GameSection>[
    for (final GameSection section in available)
      if (section != GameSection.importGames &&
          section != GameSection.diagnostics)
        section,
  ];
  final GameSection fallback = selectable.contains(GameSection.dashboard)
      ? GameSection.dashboard
      : (selectable.isNotEmpty ? selectable.first : GameSection.dashboard);

  final String? mode = _nonEmpty(defaultMode);
  if (mode == null) return fallback;

  if (mode == kSubtabModeLastUsed) {
    final String? last = _nonEmpty(lastUsed);
    if (last != null) {
      final GameSection? parsed = _tryParseByName(GameSection.values, last);
      if (parsed != null &&
          parsed != GameSection.importGames &&
          parsed != GameSection.diagnostics &&
          selectable.contains(parsed)) {
        return parsed;
      }
    }
    return fallback;
  }

  if (mode == kSubtabGroupLibrary) {
    return selectable.contains(GameSection.dashboard)
        ? GameSection.dashboard
        : (selectable.firstWhere(
            (GameSection s) =>
                gameSectionGroupOf(s) == LibrarySectionGroup.library,
            orElse: () => fallback,
          ));
  }
  if (mode == kSubtabGroupOnline || mode == GameSection.discover.name) {
    return selectable.contains(GameSection.discover)
        ? GameSection.discover
        : fallback;
  }
  final GameSection? exact = _tryParseByName(GameSection.values, mode);
  if (exact != null &&
      exact != GameSection.importGames &&
      exact != GameSection.diagnostics &&
      selectable.contains(exact)) {
    return exact;
  }
  return fallback;
}

/// Resolves the initial [GameStreamClientSection] for non-Windows desktop.
GameStreamClientSection resolveGameStreamClientInitialSection({
  required bool offersTexthooker,
  required String? defaultMode,
  required String? lastUsed,
}) {
  if (!offersTexthooker) return GameStreamClientSection.stream;
  final String? mode = _nonEmpty(defaultMode);
  if (mode == null) return GameStreamClientSection.stream;
  final String? candidate = mode == kSubtabModeLastUsed
      ? _nonEmpty(lastUsed)
      : mode;
  return candidate == kSubtabGameTexthooker
      ? GameStreamClientSection.texthooker
      : GameStreamClientSection.stream;
}

/// Resolves the initial [BrowseTab]. Maps `'extensions'` to [BrowseTab.sources].
BrowseTab resolveBrowseInitialTab({
  required List<BrowseTab> available,
  required String? defaultMode,
  required String? lastUsed,
}) {
  if (available.isEmpty) return BrowseTab.downloads;
  final BrowseTab fallback = available.first;
  final String? mode = _nonEmpty(defaultMode);
  if (mode == null) return fallback;

  final String? candidate = mode == kSubtabModeLastUsed
      ? _nonEmpty(lastUsed)
      : mode;
  if (candidate == null) return fallback;
  final BrowseTab? parsed = candidate == BrowseTab.extensions.name
      ? BrowseTab.sources
      : _tryParseByName(BrowseTab.values, candidate);
  if (parsed != null && available.contains(parsed)) return parsed;
  return fallback;
}

/// Resolves the initial [WebHubSection].
WebHubSection resolveWebHubInitialSection({
  required List<WebHubSection> available,
  required String? defaultMode,
  required String? lastUsed,
}) {
  if (available.isEmpty) return WebHubSection.browse;
  final WebHubSection fallback = available.first;
  final String? mode = _nonEmpty(defaultMode);
  if (mode == null) return fallback;

  final String? candidate = mode == kSubtabModeLastUsed
      ? _nonEmpty(lastUsed)
      : mode;
  if (candidate == null) return fallback;
  final WebHubSection? parsed = _tryParseByName(
    WebHubSection.values,
    candidate,
  );
  if (parsed != null && available.contains(parsed)) return parsed;
  return fallback;
}

String? _nonEmpty(String? value) {
  if (value == null) return null;
  final String trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

T? _tryParseByName<T extends Enum>(List<T> values, String name) {
  for (final T value in values) {
    if (value.name == name) return value;
  }
  return null;
}

MediaLibraryViewKind? _firstMediaViewInGroup(
  List<MediaLibraryViewKind> views,
  LibrarySectionGroup group,
) {
  for (final MediaLibraryViewKind view in views) {
    if (librarySectionGroupOf(view) == group) return view;
  }
  return null;
}

VideoLibrarySection? _firstVideoInGroup(
  List<VideoLibrarySection> sections,
  LibrarySectionGroup group,
) {
  for (final VideoLibrarySection section in sections) {
    final LibrarySectionGroup? g = switch (section) {
      VideoLibrarySection.home ||
      VideoLibrarySection.series ||
      VideoLibrarySection.allVideos ||
      VideoLibrarySection.mediaServers => LibrarySectionGroup.library,
      VideoLibrarySection.stremio => LibrarySectionGroup.stremio,
      VideoLibrarySection.twitch => LibrarySectionGroup.twitch,
      VideoLibrarySection.discover ||
      VideoLibrarySection.onlineSources ||
      VideoLibrarySection.extensions => LibrarySectionGroup.online,
      VideoLibrarySection.sources => null,
    };
    if (g == group) return section;
  }
  return null;
}

MusicLibrarySection? _firstMusicInGroup(
  List<MusicLibrarySection> sections,
  LibrarySectionGroup group,
) {
  for (final MusicLibrarySection section in sections) {
    if (musicLibrarySectionGroupOf(section) == group) return section;
  }
  return null;
}
