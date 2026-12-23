import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/video_library_section.dart';
import 'package:fushi/src/pages/shared/default_subtab_preferences.dart';
import 'package:fushi/src/models/preference_keys.dart';
import 'package:fushi/src/models/preferences_repository.dart';
import 'package:fushi/src/pages/implementations/browse_page.dart'
    show BrowseTab;
import 'package:fushi/src/pages/implementations/game_shared.dart'
    show GameSection;
import 'package:fushi/src/pages/implementations/game_stream_client_page.dart'
    show GameStreamClientSection;
import 'package:fushi/src/pages/implementations/media_library_shell.dart'
    show MediaLibraryViewKind;
import 'package:fushi/src/pages/implementations/music/music_library_page.dart'
    show MusicLibrarySection;
import 'package:fushi/src/pages/implementations/web_hub_page.dart'
    show WebHubSection;
import 'package:fushi/src/profile/profile_keys.dart';
import 'package:fushi_core/fushi_core.dart';

void main() {
  group('default sub-tab resolvers', () {
    test('MediaLibrary resolves factory default, fixed group, last used, and '
        'falls back safely', () {
      const List<MediaLibraryViewKind> all = <MediaLibraryViewKind>[
        MediaLibraryViewKind.library,
        MediaLibraryViewKind.discover,
        MediaLibraryViewKind.mediaServers,
        MediaLibraryViewKind.onlineSources,
        MediaLibraryViewKind.extensions,
        MediaLibraryViewKind.sources,
      ];
      expect(
        resolveMediaLibraryInitialView(
          available: all,
          defaultMode: null,
          lastUsed: 'onlineSources',
        ),
        MediaLibraryViewKind.library,
      );
      expect(
        resolveMediaLibraryInitialView(
          available: all,
          defaultMode: kSubtabGroupOnline,
          lastUsed: null,
        ),
        MediaLibraryViewKind.discover,
      );
      expect(
        resolveMediaLibraryInitialView(
          available: all,
          defaultMode: kSubtabModeLastUsed,
          lastUsed: MediaLibraryViewKind.extensions.name,
        ),
        MediaLibraryViewKind.extensions,
      );
      // Import screen is never restored.
      expect(
        resolveMediaLibraryInitialView(
          available: all,
          defaultMode: kSubtabModeLastUsed,
          lastUsed: MediaLibraryViewKind.sources.name,
        ),
        MediaLibraryViewKind.library,
      );
      // Unavailable online/server sub-tab falls back to library.
      const List<MediaLibraryViewKind> libraryOnly = <MediaLibraryViewKind>[
        MediaLibraryViewKind.library,
        MediaLibraryViewKind.sources,
      ];
      expect(
        resolveMediaLibraryInitialView(
          available: libraryOnly,
          defaultMode: kSubtabGroupOnline,
          lastUsed: null,
        ),
        MediaLibraryViewKind.library,
      );
      expect(
        resolveMediaLibraryInitialView(
          available: libraryOnly,
          defaultMode: kSubtabModeLastUsed,
          lastUsed: MediaLibraryViewKind.mediaServers.name,
        ),
        MediaLibraryViewKind.library,
      );
    });

    test('Video resolves Stremio/Online/Last used and falls back when gated '
        'out', () {
      const List<VideoLibrarySection> withStremio = <VideoLibrarySection>[
        VideoLibrarySection.home,
        VideoLibrarySection.series,
        VideoLibrarySection.allVideos,
        VideoLibrarySection.mediaServers,
        VideoLibrarySection.stremio,
        VideoLibrarySection.discover,
        VideoLibrarySection.onlineSources,
        VideoLibrarySection.extensions,
        VideoLibrarySection.sources,
      ];
      const List<VideoLibrarySection> withoutStremio = <VideoLibrarySection>[
        VideoLibrarySection.home,
        VideoLibrarySection.series,
        VideoLibrarySection.allVideos,
        VideoLibrarySection.mediaServers,
        VideoLibrarySection.sources,
      ];
      expect(
        resolveVideoInitialSection(
          available: withStremio,
          defaultMode: kSubtabGroupStremio,
          lastUsed: null,
        ),
        VideoLibrarySection.stremio,
      );
      expect(
        resolveVideoInitialSection(
          available: withoutStremio,
          defaultMode: kSubtabGroupStremio,
          lastUsed: null,
        ),
        VideoLibrarySection.home,
      );
      expect(
        resolveVideoInitialSection(
          available: withStremio,
          defaultMode: kSubtabModeLastUsed,
          lastUsed: VideoLibrarySection.series.name,
        ),
        VideoLibrarySection.series,
      );
      expect(
        resolveVideoInitialSection(
          available: withStremio,
          defaultMode: kSubtabGroupOnline,
          lastUsed: null,
        ),
        VideoLibrarySection.discover,
      );
      expect(
        resolveVideoInitialSection(
          available: withStremio,
          defaultMode: kSubtabModeLastUsed,
          lastUsed: VideoLibrarySection.sources.name,
        ),
        VideoLibrarySection.home,
      );
    });

    test('Music handles Recommend async adoption and unavailable fallback', () {
      const List<MusicLibrarySection> initialNoRecommend =
          <MusicLibrarySection>[
            MusicLibrarySection.songs,
            MusicLibrarySection.albums,
            MusicLibrarySection.artists,
            MusicLibrarySection.playlists,
            MusicLibrarySection.works,
            MusicLibrarySection.discs,
            MusicLibrarySection.sources,
          ];
      expect(
        resolveMusicInitialSection(
          available: initialNoRecommend,
          defaultMode: null,
          lastUsed: null,
        ),
        MusicLibrarySection.albums,
      );
      expect(
        resolveMusicInitialSection(
          available: initialNoRecommend,
          defaultMode: kSubtabModeLastUsed,
          lastUsed: MusicLibrarySection.recommend.name,
        ),
        MusicLibrarySection.sources,
      );
      expect(
        shouldAdoptAsyncMusicRecommend(
          defaultMode: kSubtabModeLastUsed,
          lastUsed: MusicLibrarySection.recommend.name,
          hasRecommend: true,
          userHasSwitched: false,
        ),
        isTrue,
      );
      expect(
        shouldAdoptAsyncMusicRecommend(
          defaultMode: kSubtabModeLastUsed,
          lastUsed: MusicLibrarySection.recommend.name,
          hasRecommend: true,
          userHasSwitched: true,
        ),
        isFalse,
      );
      expect(
        resolveMusicInitialSection(
          available: initialNoRecommend,
          defaultMode: kSubtabGroupOnline,
          lastUsed: null,
        ),
        MusicLibrarySection.sources,
      );
    });

    test('Games (Windows and stream client), Browse, and WebHub resolve with '
        'safe fallbacks', () {
      const List<GameSection> winGames = <GameSection>[
        GameSection.dashboard,
        GameSection.library,
        GameSection.monitor,
        GameSection.stream,
        GameSection.discover,
        GameSection.importGames,
      ];
      expect(
        resolveGameInitialSection(
          available: winGames,
          defaultMode: kSubtabModeLastUsed,
          lastUsed: GameSection.library.name,
        ),
        GameSection.library,
      );
      expect(
        resolveGameInitialSection(
          available: winGames,
          defaultMode: kSubtabModeLastUsed,
          lastUsed: GameSection.importGames.name,
        ),
        GameSection.dashboard,
      );
      expect(
        resolveGameInitialSection(
          available: winGames,
          defaultMode: kSubtabModeLastUsed,
          lastUsed: GameSection.diagnostics.name,
        ),
        GameSection.dashboard,
      );

      expect(
        resolveGameStreamClientInitialSection(
          offersTexthooker: true,
          defaultMode: kSubtabGameTexthooker,
          lastUsed: null,
        ),
        GameStreamClientSection.texthooker,
      );
      expect(
        resolveGameStreamClientInitialSection(
          offersTexthooker: false,
          defaultMode: kSubtabGameTexthooker,
          lastUsed: kSubtabGameTexthooker,
        ),
        GameStreamClientSection.stream,
      );

      expect(
        resolveBrowseInitialTab(
          available: const <BrowseTab>[
            BrowseTab.discover,
            BrowseTab.sources,
            BrowseTab.downloads,
          ],
          defaultMode: kSubtabModeLastUsed,
          lastUsed: BrowseTab.downloads.name,
        ),
        BrowseTab.downloads,
      );
      expect(
        resolveBrowseInitialTab(
          available: const <BrowseTab>[BrowseTab.downloads],
          defaultMode: kSubtabBrowseDiscover,
          lastUsed: kSubtabBrowseSources,
        ),
        BrowseTab.downloads,
      );
      expect(
        resolveBrowseInitialTab(
          available: const <BrowseTab>[
            BrowseTab.discover,
            BrowseTab.sources,
            BrowseTab.downloads,
          ],
          defaultMode: kSubtabModeLastUsed,
          lastUsed: BrowseTab.extensions.name,
        ),
        BrowseTab.sources,
      );

      expect(
        resolveWebHubInitialSection(
          available: const <WebHubSection>[
            WebHubSection.browse,
            WebHubSection.browserExtension,
          ],
          defaultMode: kSubtabModeLastUsed,
          lastUsed: WebHubSection.browserExtension.name,
        ),
        WebHubSection.browserExtension,
      );
      expect(
        resolveWebHubInitialSection(
          available: const <WebHubSection>[WebHubSection.browse],
          defaultMode: kSubtabWebExtension,
          lastUsed: kSubtabWebExtension,
        ),
        WebHubSection.browse,
      );
    });
  });

  group('PreferencesRepository & ProfileKeys', () {
    test('round-trips default/last sub-tabs and excludes them from Profile '
        'snapshots', () async {
      final FushiDatabase db = FushiDatabase.forTesting(
        DatabaseConnection(NativeDatabase.memory()),
      );
      addTearDown(db.close);
      final PreferencesRepository repo = PreferencesRepository(db);
      addTearDown(repo.dispose);
      await repo.loadFromDb();

      expect(repo.defaultSubtab(SubtabDomain.video), isNull);
      expect(repo.hasStoredDefaultSubtab(SubtabDomain.video), isFalse);
      expect(repo.lastSubtab(SubtabDomain.video), isNull);

      int notifications = 0;
      repo.addListener(() => notifications++);

      await repo.setLastSubtab(
        SubtabDomain.video,
        VideoLibrarySection.series.name,
      );
      expect(
        notifications,
        0,
        reason: 'lastSubtab should not notify listeners',
      );
      expect(
        repo.lastSubtab(SubtabDomain.video),
        VideoLibrarySection.series.name,
      );

      await repo.setDefaultSubtab(SubtabDomain.video, kSubtabModeLastUsed);
      expect(notifications, 1);
      expect(repo.hasStoredDefaultSubtab(SubtabDomain.video), isTrue);
      expect(repo.defaultSubtab(SubtabDomain.video), kSubtabModeLastUsed);

      await repo.setDefaultSubtab(SubtabDomain.video, null);
      expect(repo.defaultSubtab(SubtabDomain.video), isNull);
      expect(repo.hasStoredDefaultSubtab(SubtabDomain.video), isFalse);

      expect(
        ProfileKeys.isExcludedPref('${kDefaultSubtabPrefKeyPrefix}video'),
        isTrue,
      );
      expect(
        ProfileKeys.isExcludedPref('${kLastSubtabPrefKeyPrefix}video'),
        isTrue,
      );
    });
  });
}
