// The Twitch section of the video library. These cases hold in both kinds of
// build: with `--dart-define=FUSHI_TWITCH=true` they see the feed, without it
// they see the fallback. CI runs the file both ways.
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/video/twitch/twitch_feed_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_gate.dart';
import 'package:fushi/src/media/video/video_library_section.dart';
import 'package:fushi/src/models/app_model.dart';
import 'package:fushi/src/pages/shared/default_subtab_preferences.dart';
import 'package:fushi/src/models/subtab_navigation_request.dart';
import 'package:fushi/src/pages/implementations/video_library_shell.dart';
import 'package:fushi_core/fushi_core.dart';
import 'package:fushi_engine/media/source_library/source_library_row.dart';
import 'package:fushi_engine/media/video/metadata/video_source_scrape_task.dart';
import 'package:fushi_engine/media/video/metadata/video_source_work_planner.dart'
    show VideoSourceScrapeWork;
import 'package:fushi_engine/media/video/video_book_repository.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_platform_services.dart';

class _NoopScrapeRunner implements VideoSourceScrapeRunner {
  @override
  Future<SourceScrapeReport> scrapeSource(
    SourceLibraryRow source, {
    required VideoSourceScrapeCancellationToken cancellationToken,
    required VideoSourceScrapeProgressCallback onProgress,
    VideoSourceScrapeConfirmationCallback? onConfirmation,
    VideoSourceScrapeBatchContext? batchContext,
    List<VideoSourceScrapeWork>? plannedWorks,
    String runScope = 'source',
  }) async => SourceScrapeReport(sourceIds: <int>[source.id]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FushiDatabase database;
  late AppModel app;
  late VideoSourceScrapeTaskController scrapeController;
  late ChangeNotifier refreshSignal;
  late List<VideoLibrarySection> reported;

  setUp(() {
    LocaleSettings.setLocale(AppLocale.en);
    resetExternalSubtabRequestsForTesting();
    database = FushiDatabase.forTesting(NativeDatabase.memory());
    app = AppModel(testPlatformServices())..wireDatabaseForTesting(database);
    scrapeController = VideoSourceScrapeTaskController(_NoopScrapeRunner());
    refreshSignal = ChangeNotifier();
    reported = <VideoLibrarySection>[];
  });

  tearDown(() async {
    resetExternalSubtabRequestsForTesting();
    scrapeController.dispose();
    refreshSignal.dispose();
    await database.close();
  });

  Widget harness({VideoLibrarySection? initialSection}) => ProviderScope(
    overrides: [appProvider.overrideWith((Ref ref) => app)],
    child: TranslationProvider(
      child: MaterialApp(
        home: Scaffold(
          body: VideoLibraryShell(
            repository: VideoBookRepository(database),
            libraryRefreshSignal: refreshSignal,
            scrapeTaskController: scrapeController,
            onScrapeAll: () async {},
            onClearAllScrapeRecords: () async {},
            onScrapeSource: (_) async {},
            onVideoScanCompleted: (_, _) async {},
            onOpenScrapeTasks: () {},
            onLibraryChanged: () {},
            localLibraryPageBuilder: (_, Widget navigation, _) => Column(
              children: <Widget>[navigation, const Text('local leaf')],
            ),
            // A hidden tab: the feed is built but starts no Twitch client.
            systemBackActive: false,
            initialSection: initialSection,
            onSectionChanged: reported.add,
          ),
        ),
      ),
    ),
  );

  // Not pumpAndSettle: the feed's loading outline may animate for ever.
  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  void expectTwitchOrHome() {
    if (isTwitchSourcesAvailable) {
      expect(find.byType(TwitchFeedPage), findsOneWidget);
      expect(find.text('local leaf'), findsNothing);
    } else {
      expect(find.byType(TwitchFeedPage), findsNothing);
      expect(find.text('local leaf'), findsOneWidget);
    }
  }

  testWidgets('Twitch as the initial section shows the feed, or home', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      harness(initialSection: VideoLibrarySection.twitch),
    );
    await settle(tester);

    expectTwitchOrHome();
    expect(reported, isEmpty, reason: 'Opening is not a choice by the user');
  });

  testWidgets('a Twitch request made before the shell mounts opens it', (
    WidgetTester tester,
  ) async {
    requestExternalSubtab(SubtabDomain.video, kSubtabGroupTwitch);
    await tester.pumpWidget(harness());
    await settle(tester);

    expectTwitchOrHome();
    expect(reported, isEmpty);
  });

  testWidgets('a Twitch request switches a mounted shell', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(harness());
    await settle(tester);
    expect(find.byType(TwitchFeedPage), findsNothing);

    requestExternalSubtab(SubtabDomain.video, kSubtabGroupTwitch);
    await settle(tester);

    expectTwitchOrHome();
    expect(reported, isEmpty, reason: 'A request never changes last used');
  });

  test('last used Twitch comes back only where the build has it', () {
    VideoLibrarySection resolve(String mode, {required bool hasTwitch}) =>
        resolveVideoInitialSection(
          available: <VideoLibrarySection>[
            VideoLibrarySection.home,
            VideoLibrarySection.series,
            if (hasTwitch) VideoLibrarySection.twitch,
          ],
          defaultMode: mode,
          lastUsed: VideoLibrarySection.twitch.name,
        );

    for (final String mode in <String>[
      kSubtabModeLastUsed,
      kSubtabGroupTwitch,
    ]) {
      expect(resolve(mode, hasTwitch: true), VideoLibrarySection.twitch);
      expect(resolve(mode, hasTwitch: false), VideoLibrarySection.home);
    }
  });
}
