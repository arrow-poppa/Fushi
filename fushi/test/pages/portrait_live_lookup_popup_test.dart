import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/video/video_orientation_policy.dart';
import 'package:fushi/src/models/app_model.dart';
import 'package:fushi/src/models/module_id.dart';
import 'package:fushi/src/models/preference_keys.dart';
import 'package:fushi/src/models/preferences_repository.dart';
import 'package:fushi/src/pages/implementations/dictionary_page_mixin.dart';
import 'package:fushi/src/pages/implementations/dictionary_popup_controller.dart';
import 'package:fushi/src/pages/implementations/dictionary_popup_layer.dart';
import 'package:fushi_core/fushi_core.dart';
import 'package:fushi_dictionary/fushi_dictionary.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_inappwebview_platform.dart';
import '../helpers/popup_mining_target_overrides.dart';
import '../helpers/source_guard.dart';
import '../helpers/test_platform_services.dart';
import 'video_fushi_page_source_corpus.dart';

/// The lookup card next to a live chat in portrait: it floats at the word with
/// the usual corner grip, or is docked at the height the user gave it.
///
/// The player page cannot be mounted here (libmpv), so its geometry is driven
/// through a host with the same hooks, and the page's own wiring of them is
/// read from its source at the end.
const double _videoBottom = 240;

class _DockModel extends AppModel {
  _DockModel({required this.docked}) : super(testPlatformServices());

  /// The dock switch of the video module.
  final bool docked;

  double maxWidth = 340;
  double maxHeight = 360;

  @override
  bool popupBottomDockedIn(ModuleId module) => docked;

  @override
  int get maximumTerms => 10;

  @override
  double get popupMaxWidth => maxWidth;

  @override
  double get popupMaxHeight => maxHeight;

  @override
  void setPopupMaxWidth(double width) => maxWidth = width;

  @override
  void setPopupMaxHeight(double height) => maxHeight = height;

  @override
  double get dictionaryFontSize => 16;

  @override
  double get appUiScale => 1;

  @override
  List<String> get enabledAudioSources => const <String>[];

  @override
  void addToDictionaryHistory({required DictionarySearchResult result}) {}

  @override
  void addToSearchHistory({
    required String historyKey,
    required String searchTerm,
  }) {}

  @override
  Future<DictionarySearchResult> searchDictionary({
    required String searchTerm,
    required bool searchWithWildcards,
    int? overrideMaximumTerms,
    bool useCache = true,
    bool allowRemoteLookup = true,
  }) async => DictionarySearchResult(
    searchTerm: searchTerm,
    entries: <DictionaryEntry>[
      DictionaryEntry(word: searchTerm, reading: '', meaning: 'meaning'),
    ],
  );
}

class _ChatHost extends ConsumerStatefulWidget {
  const _ChatHost({super.key, required this.liveLayout});

  final bool liveLayout;

  @override
  ConsumerState<_ChatHost> createState() => _ChatHostState();
}

class _ChatHostState extends ConsumerState<_ChatHost> with DictionaryPageMixin {
  final DictionaryPopupController controller = DictionaryPopupController(
    lowMemory: false,
  );

  @override
  AppModel get mixinAppModel => ref.read(appProvider);

  @override
  ThemeData get mixinTheme => Theme.of(context);

  @override
  ModuleId? get lookupHostModule => ModuleId.video;

  @override
  bool get lookupHostForcesBottomDock => videoPortraitForcesLookupDock(
    portrait: true,
    liveLayout: widget.liveLayout,
    dockPreferred: mixinAppModel.popupBottomDockedFor(lookupHostModule),
  );

  @override
  double lookupHostDockedHeight(Size screen) => VideoLiveLookupHeights(
    screen: screen,
    videoBottom: _videoBottom,
    remembered: 300,
  ).at(VideoLiveLookupRest.remembered);

  @override
  double lookupHostTopReserve(Size screen) => _videoBottom;

  Future<void> lookUp(Rect word) async {
    await pushNestedPopup(
      query: 'word',
      selectionRect: word,
      controller: controller,
      replaceStack: true,
      autoRead: false,
    );
    setState(() {
      for (final DictionaryPopupEntry entry in controller.entries) {
        controller.revealRendered(entry);
      }
      controller.endSearchUi();
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (BuildContext context, BoxConstraints constraints) => Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        for (int i = 0; i < controller.entries.length; i++)
          buildNestedPopupLayer(
            index: i,
            screen: constraints.biggest,
            controller: controller,
            onPush:
                (
                  String text,
                  Rect rect,
                  List<FushiRubySpan> _,
                  String _,
                ) async => 0,
            onPop: (int index) {},
          ),
      ],
    ),
  );
}

Future<_ChatHostState> _pumpHost(
  WidgetTester tester,
  _DockModel model, {
  required Size screen,
  bool liveLayout = true,
}) async {
  tester.view.physicalSize = screen;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final GlobalKey<_ChatHostState> key = GlobalKey<_ChatHostState>();
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[
        appProvider.overrideWith((Ref ref) => model),
        ...popupMiningTargetTestOverrides(),
      ],
      child: TranslationProvider(
        child: MaterialApp(
          home: Scaffold(
            body: _ChatHost(key: key, liveLayout: liveLayout),
          ),
        ),
      ),
    ),
  );
  return key.currentState!;
}

DictionaryPopupLayer _layer(WidgetTester tester) =>
    tester.widget<DictionaryPopupLayer>(find.byType(DictionaryPopupLayer));

/// The place the card is given on the screen.
Rect _card(WidgetTester tester) {
  final Positioned box = tester.widget<Positioned>(
    find
        .descendant(
          of: find.byType(DictionaryPopupEntryBinding),
          matching: find.byType(Positioned),
        )
        .first,
  );
  return Rect.fromLTWH(box.left!, box.top!, box.width!, box.height!);
}

void main() {
  setUpAll(installFakeInAppWebViewPlatform);
  setUp(() => LocaleSettings.setLocale(AppLocale.en));

  group('floating', () {
    for (final Size screen in const <Size>[
      Size(360, 640),
      Size(390, 844),
      Size(800, 1280),
    ]) {
      testWidgets('the card stays in the chat at ${screen.width.round()}x'
          '${screen.height.round()}', (WidgetTester tester) async {
        final _ChatHostState host = await _pumpHost(
          tester,
          _DockModel(docked: false),
          screen: screen,
        );
        final Rect chat = Rect.fromLTRB(
          0,
          _videoBottom,
          screen.width,
          screen.height,
        );
        // A word at the top, in the middle and at the end of the chat.
        for (final Rect word in <Rect>[
          const Rect.fromLTWH(20, _videoBottom + 8, 40, 18),
          Rect.fromLTWH(screen.width - 60, chat.center.dy, 40, 18),
          Rect.fromLTWH(20, screen.height - 40, 40, 18),
        ]) {
          await host.lookUp(word);
          await tester.pump(const Duration(milliseconds: 400));
          final Rect card = _card(tester);
          expect(chat.contains(card.topLeft), isTrue, reason: '$word → $card');
          expect(card.right, lessThanOrEqualTo(chat.right));
          expect(card.bottom, lessThanOrEqualTo(chat.bottom));
          expect(card.overlaps(word), isFalse, reason: '$word → $card');
          expect(card.height, greaterThan(100));
          expect(_layer(tester).showResizeGrip, isTrue);
          expect(_layer(tester).bottomDocked, isFalse);
        }
      });
    }

    testWidgets('the corner grip sizes it without leaving the chat', (
      WidgetTester tester,
    ) async {
      final _DockModel model = _DockModel(docked: false);
      const Size screen = Size(390, 844);
      final _ChatHostState host = await _pumpHost(
        tester,
        model,
        screen: screen,
      );
      await host.lookUp(const Rect.fromLTWH(20, 700, 40, 18));
      await tester.pump(const Duration(milliseconds: 400));
      final Rect before = _card(tester);

      _layer(tester).onResizeStart!();
      await tester.pump();
      _layer(tester).onResizeUpdate!(const Offset(-40, -60));
      await tester.pump();
      expect(_card(tester).width, before.width - 40);
      expect(_card(tester).height, before.height - 60);
      _layer(tester).onResizeUpdate!(const Offset(900, 900));
      await tester.pump();
      final Rect grown = _card(tester);
      expect(grown.topLeft, before.topLeft);
      expect(grown.right, lessThanOrEqualTo(screen.width));
      expect(grown.bottom, lessThanOrEqualTo(screen.height));
      _layer(tester).onResizeEnd!();
      await tester.pump();
      expect(
        model.maxWidth,
        greaterThan(340),
        reason: 'kept like anywhere else',
      );
    });
  });

  testWidgets('docked, it has the height it was given and no corner grip', (
    WidgetTester tester,
  ) async {
    final _ChatHostState host = await _pumpHost(
      tester,
      _DockModel(docked: true),
      screen: const Size(390, 844),
    );
    await host.lookUp(const Rect.fromLTWH(20, 700, 40, 18));
    await tester.pump(const Duration(milliseconds: 400));
    expect(_card(tester), const Rect.fromLTWH(0, 844 - 6 - 300, 390, 300));
    expect(_layer(tester).showResizeGrip, isFalse);
    expect(_layer(tester).bottomDocked, isTrue);
  });

  testWidgets('with subtitles to study it is docked whatever the switch says', (
    WidgetTester tester,
  ) async {
    final _ChatHostState host = await _pumpHost(
      tester,
      _DockModel(docked: false),
      screen: const Size(390, 844),
      liveLayout: false,
    );
    await host.lookUp(const Rect.fromLTWH(20, 700, 40, 18));
    await tester.pump(const Duration(milliseconds: 400));
    expect(_layer(tester).showResizeGrip, isFalse);
    expect(_layer(tester).bottomDocked, isTrue);
  });

  test(
    'the height is remembered, and half the screen until it is set',
    () async {
      expect(kKnownPreferenceKeys, contains('video_portrait_lookup_height'));
      final FushiDatabase db = FushiDatabase.forTesting(
        NativeDatabase.memory(),
      );
      addTearDown(db.close);
      final PreferencesRepository prefs = PreferencesRepository(db);
      await prefs.loadFromDb();
      expect(prefs.videoPortraitLookupHeight, 0);

      // Released handles are read back in the same frame.
      final Future<void> written = prefs.setVideoPortraitLookupHeight(437.5);
      expect(prefs.videoPortraitLookupHeight, 437.5);
      await written;

      final PreferencesRepository reopened = PreferencesRepository(db);
      await reopened.loadFromDb();
      expect(reopened.videoPortraitLookupHeight, 437.5);
      await reopened.setVideoPortraitLookupHeight(0);
      expect(reopened.videoPortraitLookupHeight, 0);
    },
  );

  group('the player page', () {
    final String page = maskComments(readVideoFushiSource());

    test('asks the dock switch only next to a live chat alone', () {
      final String forces = methodBody(
        page,
        'bool get lookupHostForcesBottomDock',
      );
      expect(forces, contains('portrait: _portraitScreen'));
      expect(forces, contains('liveLayout: _portraitLiveLayout'));
      expect(
        forces,
        contains(
          'dockPreferred: appModel.popupBottomDockedFor(lookupHostModule)',
        ),
      );
      expect(
        compactCode(page),
        contains(
          compactCode(
            '_portraitLiveLayout = _portraitLiveChatOnly && '
            'portrait != VideoPortraitLayoutKind.none;',
          ),
        ),
      );
    });

    test('the handle of the docked card keeps the height it is released at', () {
      final String handle = compactCode(
        methodBody(
          page,
          'Widget _buildPortraitLookupDragHandle(Size screen, ColorScheme cs)',
        ),
      );
      // Released: that height, at once, without a snap.
      expect(
        handle,
        contains(
          compactCode(
            'if (live) { _restLiveLookup(VideoLiveLookupRest.remembered, '
            'height: _portraitLookupSheetHeight(screen),); return; }',
          ),
        ),
      );
      // A tap changes places, a double tap goes back to half the screen; next
      // to subtitles a tap does not wait for a second one.
      expect(
        handle,
        contains(
          compactCode('_liveLookupHeights(screen).afterTap(_liveLookupRest)'),
        ),
      );
      expect(
        handle,
        contains(
          compactCode(
            'onDoubleTap: live ? () => _restLiveLookup('
            'VideoLiveLookupRest.remembered, height: 0) : null',
          ),
        ),
      );
    });
  });
}
