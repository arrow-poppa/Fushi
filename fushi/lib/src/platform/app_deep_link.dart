import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:fushi/src/anki/source_review_navigation.dart';
import 'package:fushi/src/models/home_tab.dart';
import 'package:fushi/src/models/module_id.dart';
import 'package:fushi/src/models/subtab_domain.dart';
import 'package:fushi/src/pages/implementations/browse_page.dart'
    show BrowseTab;
import 'package:fushi/src/platform/app_shortcut_router.dart'
    show landOnHomeTab, unwindToHomeRoute;

/// Accepted deep-link schemes: `fushi://` (production) and `fushi-bench://`
/// (side-by-side Fushi Bench build).
const Set<String> kAppDeepLinkSchemes = <String>{'fushi', 'fushi-bench'};

/// Media type targeted by direct resume deep links (`reader/last`, `video/last`,
/// `manga/last`).
enum AppDeepLinkResumeKind {
  book(HomeTab.books, ModuleId.books, SubtabDomain.books),
  video(HomeTab.video, ModuleId.video, SubtabDomain.video),
  manga(HomeTab.manga, ModuleId.manga, SubtabDomain.manga);

  const AppDeepLinkResumeKind(this.fallbackTab, this.module, this.subtabDomain);

  final HomeTab fallbackTab;
  final ModuleId module;
  final SubtabDomain subtabDomain;
}

/// Pure, allowlisted global navigation deep link (`fushi://...` or
/// `fushi-bench://...`).
///
/// Deliberately excludes:
/// - `lookup` (owned on Android by `:popup` `PopupDictFlutterActivity`)
/// - `youtube` (reserved for a future native YouTube module)
/// - `auth`, `source`, `pair`, `leaderboard`, `shortcut`, `widget`
sealed class AppDeepLink {
  const AppDeepLink();

  /// Strict allowlist parser. Returns `null` on unknown schemes, hosts, extra
  /// path segments, or malformed percent-encoding without ever throwing.
  static AppDeepLink? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      return _parse(raw);
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  static AppDeepLink? _parse(String raw) {
    final Uri? uri = Uri.tryParse(raw.trim());
    if (uri == null) return null;
    final String scheme = uri.scheme.toLowerCase();
    if (!kAppDeepLinkSchemes.contains(scheme)) return null;
    final String host = uri.host.toLowerCase();
    if (host.isEmpty) return null;

    final List<String> segments = <String>[
      for (final String seg in uri.pathSegments)
        if (seg.isNotEmpty) seg.toLowerCase(),
    ];
    if (segments.length > 1) return null;
    final String? sub = segments.isEmpty ? null : segments.first;

    return switch (host) {
      'home' when sub == null => const AppDeepLinkTab(
        HomeTab.home,
        module: ModuleId.home,
      ),
      'stremio' when sub == null => const AppDeepLinkTab(
        HomeTab.video,
        module: ModuleId.video,
        subtabDomain: SubtabDomain.video,
        subtabToken: kSubtabGroupStremio,
      ),
      // `fushi://twitch` only: a Twitch sign-in redirect is
      // `fushi://auth/twitch`, host `auth`, which this parser never takes.
      'twitch' when sub == null => const AppDeepLinkTab(
        HomeTab.video,
        module: ModuleId.video,
        subtabDomain: SubtabDomain.video,
        subtabToken: kSubtabGroupTwitch,
      ),
      'videos' || 'video' => switch (sub) {
        null => const AppDeepLinkTab(HomeTab.video, module: ModuleId.video),
        'library' => const AppDeepLinkTab(
          HomeTab.video,
          module: ModuleId.video,
          subtabDomain: SubtabDomain.video,
          subtabToken: kSubtabGroupLibrary,
        ),
        'stremio' => const AppDeepLinkTab(
          HomeTab.video,
          module: ModuleId.video,
          subtabDomain: SubtabDomain.video,
          subtabToken: kSubtabGroupStremio,
        ),
        'twitch' => const AppDeepLinkTab(
          HomeTab.video,
          module: ModuleId.video,
          subtabDomain: SubtabDomain.video,
          subtabToken: kSubtabGroupTwitch,
        ),
        'online' => const AppDeepLinkTab(
          HomeTab.video,
          module: ModuleId.video,
          subtabDomain: SubtabDomain.video,
          subtabToken: kSubtabGroupOnline,
        ),
        'last' => const AppDeepLinkResume(AppDeepLinkResumeKind.video),
        _ => null,
      },
      'books' => switch (sub) {
        null => const AppDeepLinkTab(HomeTab.books, module: ModuleId.books),
        'library' => const AppDeepLinkTab(
          HomeTab.books,
          module: ModuleId.books,
          subtabDomain: SubtabDomain.books,
          subtabToken: kSubtabGroupLibrary,
        ),
        'online' => const AppDeepLinkTab(
          HomeTab.books,
          module: ModuleId.books,
          subtabDomain: SubtabDomain.books,
          subtabToken: kSubtabGroupOnline,
        ),
        'last' => const AppDeepLinkResume(AppDeepLinkResumeKind.book),
        _ => null,
      },
      'reader' when sub == 'last' => const AppDeepLinkResume(
        AppDeepLinkResumeKind.book,
      ),
      'manga' => switch (sub) {
        null => const AppDeepLinkTab(HomeTab.manga, module: ModuleId.manga),
        'library' => const AppDeepLinkTab(
          HomeTab.manga,
          module: ModuleId.manga,
          subtabDomain: SubtabDomain.manga,
          subtabToken: kSubtabGroupLibrary,
        ),
        'online' => const AppDeepLinkTab(
          HomeTab.manga,
          module: ModuleId.manga,
          subtabDomain: SubtabDomain.manga,
          subtabToken: kSubtabGroupOnline,
        ),
        'last' => const AppDeepLinkResume(AppDeepLinkResumeKind.manga),
        _ => null,
      },
      'music' => switch (sub) {
        null => const AppDeepLinkTab(HomeTab.music, module: ModuleId.music),
        'library' => const AppDeepLinkTab(
          HomeTab.music,
          module: ModuleId.music,
          subtabDomain: SubtabDomain.music,
          subtabToken: kSubtabGroupLibrary,
        ),
        'online' => const AppDeepLinkTab(
          HomeTab.music,
          module: ModuleId.music,
          subtabDomain: SubtabDomain.music,
          subtabToken: kSubtabGroupOnline,
        ),
        _ => null,
      },
      'browse' => switch (sub) {
        null => const AppDeepLinkTab(HomeTab.browse, module: ModuleId.browse),
        'discover' => const AppDeepLinkTab(
          HomeTab.browse,
          module: ModuleId.browse,
          browseTab: BrowseTab.discover,
        ),
        'sources' => const AppDeepLinkTab(
          HomeTab.browse,
          module: ModuleId.browse,
          browseTab: BrowseTab.sources,
        ),
        'downloads' => const AppDeepLinkTab(
          HomeTab.browse,
          module: ModuleId.browse,
          browseTab: BrowseTab.downloads,
        ),
        _ => null,
      },
      'browser' || 'web' when sub == null => const AppDeepLinkTab(
        HomeTab.web,
        module: ModuleId.web,
        subtabDomain: SubtabDomain.web,
        subtabToken: kSubtabWebBrowse,
      ),
      'dictionaries' || 'dict' when sub == null => const AppDeepLinkTab(
        HomeTab.dictionaries,
        module: ModuleId.lookup,
        focusLookupSearch: true,
      ),
      'review' || 'srs' when sub == null => const AppDeepLinkTab(
        HomeTab.srs,
        module: ModuleId.srs,
      ),
      'settings' when sub == null => const AppDeepLinkTab(HomeTab.settings),
      _ => null,
    };
  }
}

final class AppDeepLinkTab extends AppDeepLink {
  const AppDeepLinkTab(
    this.tab, {
    this.module,
    this.subtabDomain,
    this.subtabToken,
    this.browseTab,
    this.focusLookupSearch = false,
  });

  final HomeTab tab;
  final ModuleId? module;
  final SubtabDomain? subtabDomain;
  final String? subtabToken;
  final BrowseTab? browseTab;
  final bool focusLookupSearch;

  @override
  bool operator ==(Object other) =>
      other is AppDeepLinkTab &&
      other.tab == tab &&
      other.module == module &&
      other.subtabDomain == subtabDomain &&
      other.subtabToken == subtabToken &&
      other.browseTab == browseTab &&
      other.focusLookupSearch == focusLookupSearch;

  @override
  int get hashCode => Object.hash(
    tab,
    module,
    subtabDomain,
    subtabToken,
    browseTab,
    focusLookupSearch,
  );

  @override
  String toString() =>
      'AppDeepLinkTab($tab, subtab: $subtabDomain/$subtabToken, browse: $browseTab)';
}

final class AppDeepLinkResume extends AppDeepLink {
  const AppDeepLinkResume(this.kind);

  final AppDeepLinkResumeKind kind;

  @override
  bool operator ==(Object other) =>
      other is AppDeepLinkResume && other.kind == kind;

  @override
  int get hashCode => kind.hashCode;

  @override
  String toString() => 'AppDeepLinkResume($kind)';
}

/// Cold-start queue for global deep links (coalesces rapid intents to the
/// latest one until `appModel.isInitialised` is ready).
class AppDeepLinkQueue {
  AppDeepLinkQueue({required this.isActive, required this.run});

  final bool Function() isActive;
  final Future<void> Function(AppDeepLink link) run;

  AppDeepLink? _pending;
  bool _scheduled = false;

  @visibleForTesting
  AppDeepLink? get pending => _pending;

  void enqueue(AppDeepLink link, {required bool ready}) {
    _pending = link;
    if (ready) schedule();
  }

  void schedule() {
    if (_scheduled || _pending == null) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      final AppDeepLink? link = _pending;
      _pending = null;
      if (link != null && isActive()) unawaited(run(link));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }
}

/// Resolved resume action returned by the platform/app layer.
final class ResolvedResumeTarget {
  const ResolvedResumeTarget({
    required this.isAlreadyOpen,
    required this.open,
    this.fallbackSubtabToken = kSubtabGroupLibrary,
    this.prepareForeground,
  });

  /// True when the exact same book/manga/video/episode is already open on
  /// screen — the router short-circuits without closing or reloading it.
  final bool isAlreadyOpen;

  /// Sub-tab to select on the fallback tab (`kSubtabGroupLibrary` or
  /// `kSubtabGroupStremio`).
  final String fallbackSubtabToken;

  /// Optional balanced guard acquired before switching tabs/unwinding and
  /// released once launching fails or the opened route completes.
  final VoidCallback Function()? prepareForeground;

  /// Opens the media once any previous media route has unwound cleanly.
  final Future<void> Function() open;
}

/// Executes an [AppDeepLink] cleanly across cold starts, warm switches, active
/// media unwinding, module/feature gates, and idempotency checks.
Future<void> runAppDeepLink(
  AppDeepLink link, {
  required ModuleVisibility visibility,
  required bool onboardingCompleted,
  required bool stremioAvailable,
  bool twitchAvailable = false,
  required NavigatorState? navigator,
  required void Function(HomeTab tab) selectHomeTab,
  required void Function(SubtabDomain domain, String token) selectSubtab,
  required void Function(BrowseTab tab) selectBrowseTab,
  required VoidCallback focusDictionarySearch,
  required Future<ResolvedResumeTarget?> Function(AppDeepLinkResumeKind kind)
  resolveResume,
  HomeTab? Function()? fallbackHomeTab,
  ExternalMediaNavigation? media,
}) async {
  final ExternalMediaNavigation mediaNavigation =
      media ?? ExternalMediaNavigation.instance;

  switch (link) {
    case AppDeepLinkTab():
      final ModuleId? module = link.module;
      HomeTab targetTab = link.tab;
      if (module != null && !visibility.isEnabled(module)) {
        if (link.tab == HomeTab.home) {
          final HomeTab? fallback = fallbackHomeTab?.call();
          if (fallback == null) return;
          targetTab = fallback;
        } else {
          return;
        }
      }

      if (link.subtabDomain != null && link.subtabToken != null) {
        final bool unavailable =
            link.subtabDomain == SubtabDomain.video &&
            ((link.subtabToken == kSubtabGroupStremio && !stremioAvailable) ||
                (link.subtabToken == kSubtabGroupTwitch && !twitchAvailable));
        final String resolvedToken = unavailable
            ? kSubtabGroupLibrary
            : link.subtabToken!;
        selectSubtab(link.subtabDomain!, resolvedToken);
      }

      if (!onboardingCompleted) {
        selectHomeTab(targetTab);
        return;
      }

      await landOnHomeTab(
        targetTab,
        navigator: navigator,
        selectHomeTab: selectHomeTab,
        media: mediaNavigation,
      );
      if (navigator != null && navigator.mounted && navigator.canPop()) {
        return;
      }
      if (link.browseTab != null) {
        selectBrowseTab(link.browseTab!);
      }
      if (link.focusLookupSearch) {
        focusDictionarySearch();
      }
      return;

    case AppDeepLinkResume(:final AppDeepLinkResumeKind kind):
      if (!visibility.isEnabled(kind.module)) return;
      if (!onboardingCompleted) {
        selectSubtab(kind.subtabDomain, kSubtabGroupLibrary);
        selectHomeTab(kind.fallbackTab);
        return;
      }

      VoidCallback? endForeground;
      Future<void>? openFuture;
      await mediaNavigation.navigate(() async {
        final ResolvedResumeTarget? resolved = await resolveResume(kind);
        if (resolved != null && resolved.isAlreadyOpen) return;

        final String fallbackSubtab =
            resolved?.fallbackSubtabToken ?? kSubtabGroupLibrary;
        endForeground = resolved?.prepareForeground?.call();
        bool unwound = true;
        try {
          selectSubtab(kind.subtabDomain, fallbackSubtab);
          selectHomeTab(kind.fallbackTab);
          if (navigator != null) {
            await unwindToHomeRoute(navigator, media: mediaNavigation);
            unwound = !navigator.mounted || !navigator.canPop();
          }
          if (unwound && resolved != null) {
            openFuture = resolved.open();
          }
        } finally {
          if (openFuture == null) {
            endForeground?.call();
            endForeground = null;
          }
        }
      });
      if (openFuture == null) return;
      try {
        await openFuture;
      } finally {
        endForeground?.call();
      }
  }
}
