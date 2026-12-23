/// 「导航与首页」一级分类：应用骨架怎么走——有哪些模块、底栏长什么样、打开
/// 落在哪一页、首页放什么、跨页跳转怎么记。
///
/// 这些项原本散在外观与系统两页，但都回答「怎么在应用里移动」，与配色、字体
/// 无关。各项仍留在原文件（依赖那里的私有 helper），以顶层 builder 导出，
/// 本文件只按分区装配。
library;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/media/discovery/user_server_discovery_view.dart';
import 'package:fushi/src/media/video/stremio/stremio_gate.dart';
import 'package:fushi/src/media/video/twitch/twitch_gate.dart';
import 'package:fushi/src/models/app_model.dart';
import 'package:fushi/src/pages/shared/default_subtab_preferences.dart';
import 'package:fushi/src/models/home_tab.dart';
import 'package:fushi/src/models/module_id.dart';
import 'package:fushi/src/models/store_compliance.dart';
import 'package:fushi/src/pages/implementations/browse_online_sources_view.dart'
    show
        OnlineSourcesDomain,
        isOnlineSourcesDomainAvailable,
        visibleOnlineSourcesDomains;
import 'package:fushi/src/pages/implementations/home_page.dart'
    show homeNavItemFor;
import 'package:fushi/src/settings/settings_context.dart';
import 'package:fushi/src/settings/settings_destination.dart';
import 'package:fushi/src/settings/settings_destination_id.dart';
import 'package:fushi/src/settings/settings_schema_appearance.dart';
import 'package:fushi/src/settings/settings_schema_system.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi_engine/media/discovery/discovery_models.dart';

const List<DiscoveryMediaKind> _kBookDiscoveryKinds = <DiscoveryMediaKind>[
  DiscoveryMediaKind.novel,
  DiscoveryMediaKind.audiobook,
];
const List<DiscoveryMediaKind> _kMangaDiscoveryKinds = <DiscoveryMediaKind>[
  DiscoveryMediaKind.manga,
];

SettingsDestination buildNavigationDestination() {
  return SettingsDestination(
    id: SettingsDestinationId.navigation,
    title: t.settings_navigation_title,
    summary: t.settings_navigation_summary,
    icon: FushiIcons.dashboardCustomize,
    sections: <SettingsSection>[
      buildModulesSection(),
      // 启动页与底栏三项放一组：启动页的选项就是底栏上的页面，底栏样式 / 文字 /
      // 方向决定这些页面怎么摆。
      SettingsSection(
        id: 'navigation.section.startup_bar',
        presentation: SettingsSectionPresentation.alwaysExpanded,
        title: t.settings_navigation_section_startup_bar,
        items: <SettingsItem>[
          buildStartupPageItem(),
          buildNavBarStyleItem(),
          buildNavBarLabelsItem(),
          buildReverseNavigationBarItem(),
        ],
      ),
      buildDefaultSubtabsSection(),
      buildHomePanelsSection(),
      buildJumpHistorySection(),
    ],
  );
}

SettingsSection buildDefaultSubtabsSection() {
  return SettingsSection(
    id: 'navigation.section.default_subtabs',
    presentation: SettingsSectionPresentation.alwaysExpanded,
    title: t.settings_navigation_section_default_subtabs,
    items: <SettingsItem>[
      _buildDefaultSubtabItem(
        id: 'navigation.default_subtab.books',
        domain: SubtabDomain.books,
        module: ModuleId.books,
        tab: HomeTab.books,
        title: t.settings_navigation_default_subtab_books,
        staticOptions: _mediaLibraryStaticOptions(),
        optionsBuilder: _booksSubtabOptions,
        defaultTokenOf: (_) => kSubtabGroupLibrary,
        staticDefaultValue: kSubtabGroupLibrary,
      ),
      _buildDefaultSubtabItem(
        id: 'navigation.default_subtab.manga',
        domain: SubtabDomain.manga,
        module: ModuleId.manga,
        tab: HomeTab.manga,
        title: t.settings_navigation_default_subtab_manga,
        staticOptions: _mediaLibraryStaticOptions(),
        optionsBuilder: _mangaSubtabOptions,
        defaultTokenOf: (_) => kSubtabGroupLibrary,
        staticDefaultValue: kSubtabGroupLibrary,
      ),
      _buildDefaultSubtabItem(
        id: 'navigation.default_subtab.video',
        domain: SubtabDomain.video,
        module: ModuleId.video,
        tab: HomeTab.video,
        title: t.settings_navigation_default_subtab_video,
        staticOptions: <SettingsSegmentOption<String>>[
          _lastUsedOption(),
          SettingsSegmentOption<String>(
            value: kSubtabGroupLibrary,
            label: t.library_view_media,
          ),
          const SettingsSegmentOption<String>(
            value: kSubtabGroupStremio,
            label: 'Stremio',
          ),
          const SettingsSegmentOption<String>(
            value: kSubtabGroupTwitch,
            label: 'Twitch',
          ),
          SettingsSegmentOption<String>(
            value: kSubtabGroupOnline,
            label: t.library_view_online,
          ),
        ],
        optionsBuilder: _videoSubtabOptions,
        defaultTokenOf: (_) => kSubtabGroupLibrary,
        staticDefaultValue: kSubtabGroupLibrary,
      ),
      _buildDefaultSubtabItem(
        id: 'navigation.default_subtab.music',
        domain: SubtabDomain.music,
        module: ModuleId.music,
        tab: HomeTab.music,
        title: t.settings_navigation_default_subtab_music,
        staticOptions: _mediaLibraryStaticOptions(),
        optionsBuilder: (_) => _mediaLibraryStaticOptions(),
        defaultTokenOf: (_) => kSubtabGroupLibrary,
        staticDefaultValue: kSubtabGroupLibrary,
      ),
      _buildDefaultSubtabItem(
        id: 'navigation.default_subtab.games',
        domain: SubtabDomain.games,
        module: ModuleId.games,
        tab: HomeTab.games,
        title: t.settings_navigation_default_subtab_games,
        staticOptions: <SettingsSegmentOption<String>>[
          _lastUsedOption(),
          SettingsSegmentOption<String>(
            value: kSubtabGroupLibrary,
            label: t.game_library,
          ),
          SettingsSegmentOption<String>(
            value: kSubtabBrowseDiscover,
            label: t.library_view_discover,
          ),
          SettingsSegmentOption<String>(
            value: kSubtabGameStream,
            label: t.game_stream_tab,
          ),
          SettingsSegmentOption<String>(
            value: kSubtabGameTexthooker,
            label: t.texthooker,
          ),
        ],
        optionsBuilder: _gamesSubtabOptions,
        defaultTokenOf: (AppModel appModel) =>
            appModel.gamesModuleForm == GamesModuleForm.streamClient
            ? kSubtabGameStream
            : kSubtabGroupLibrary,
        dynamicDefault: true,
      ),
      _buildDefaultSubtabItem(
        id: 'navigation.default_subtab.browse',
        domain: SubtabDomain.browse,
        module: ModuleId.browse,
        tab: HomeTab.browse,
        title: t.settings_navigation_default_subtab_browse,
        staticOptions: <SettingsSegmentOption<String>>[
          _lastUsedOption(),
          SettingsSegmentOption<String>(
            value: kSubtabBrowseDiscover,
            label: t.library_view_discover,
          ),
          SettingsSegmentOption<String>(
            value: kSubtabBrowseSources,
            label: t.media_import_segment_sources,
          ),
          SettingsSegmentOption<String>(
            value: kSubtabBrowseDownloads,
            label: t.nav_downloads,
          ),
        ],
        optionsBuilder: _browseSubtabOptions,
        defaultTokenOf: (AppModel appModel) {
          final List<SettingsSegmentOption<String>> opts = _browseSubtabOptions(
            appModel,
          );
          return opts.length >= 2 ? opts[1].value : kSubtabBrowseDownloads;
        },
        dynamicDefault: true,
      ),
      _buildDefaultSubtabItem(
        id: 'navigation.default_subtab.web',
        domain: SubtabDomain.web,
        module: ModuleId.web,
        tab: HomeTab.web,
        title: t.settings_navigation_default_subtab_web,
        staticOptions: <SettingsSegmentOption<String>>[
          _lastUsedOption(),
          SettingsSegmentOption<String>(
            value: kSubtabWebBrowse,
            label: t.web_hub_browse,
          ),
          SettingsSegmentOption<String>(
            value: kSubtabWebExtension,
            label: t.nav_browser_extension,
          ),
        ],
        optionsBuilder: _webSubtabOptions,
        defaultTokenOf: (_) => kSubtabWebBrowse,
        staticDefaultValue: kSubtabWebBrowse,
      ),
    ],
  );
}

SettingsSegmentOption<String> _lastUsedOption() =>
    SettingsSegmentOption<String>(
      value: kSubtabModeLastUsed,
      label: t.settings_navigation_default_subtab_last_used,
    );

List<SettingsSegmentOption<String>> _mediaLibraryStaticOptions() =>
    <SettingsSegmentOption<String>>[
      _lastUsedOption(),
      SettingsSegmentOption<String>(
        value: kSubtabGroupLibrary,
        label: t.library_view_media,
      ),
      SettingsSegmentOption<String>(
        value: kSubtabGroupOnline,
        label: t.library_view_online,
      ),
    ];

List<SettingsSegmentOption<String>> _booksSubtabOptions(AppModel appModel) {
  final bool hasOnline =
      isOnlineSourcesDomainAvailable(OnlineSourcesDomain.novel) ||
      StoreRestrictedCapability.externalDiscovery.isAvailable ||
      userServerDiscoverViewAvailable(
        appModel.mediaDiscoveryService,
        _kBookDiscoveryKinds,
      );
  return <SettingsSegmentOption<String>>[
    _lastUsedOption(),
    SettingsSegmentOption<String>(
      value: kSubtabGroupLibrary,
      label: t.library_view_media,
    ),
    if (hasOnline)
      SettingsSegmentOption<String>(
        value: kSubtabGroupOnline,
        label: t.library_view_online,
      ),
  ];
}

List<SettingsSegmentOption<String>> _mangaSubtabOptions(AppModel appModel) {
  final bool hasOnline =
      isOnlineSourcesDomainAvailable(OnlineSourcesDomain.manga) ||
      StoreRestrictedCapability.externalDiscovery.isAvailable ||
      userServerDiscoverViewAvailable(
        appModel.mediaDiscoveryService,
        _kMangaDiscoveryKinds,
      );
  return <SettingsSegmentOption<String>>[
    _lastUsedOption(),
    SettingsSegmentOption<String>(
      value: kSubtabGroupLibrary,
      label: t.library_view_media,
    ),
    if (hasOnline)
      SettingsSegmentOption<String>(
        value: kSubtabGroupOnline,
        label: t.library_view_online,
      ),
  ];
}

List<SettingsSegmentOption<String>> _videoSubtabOptions(AppModel appModel) {
  final bool hasOnline =
      isOnlineSourcesDomainAvailable(OnlineSourcesDomain.video) ||
      StoreRestrictedCapability.externalDiscovery.isAvailable;
  return <SettingsSegmentOption<String>>[
    _lastUsedOption(),
    SettingsSegmentOption<String>(
      value: kSubtabGroupLibrary,
      label: t.library_view_media,
    ),
    if (isStremioSourcesAvailable)
      const SettingsSegmentOption<String>(
        value: kSubtabGroupStremio,
        label: 'Stremio',
      ),
    if (isTwitchSourcesAvailable)
      const SettingsSegmentOption<String>(
        value: kSubtabGroupTwitch,
        label: 'Twitch',
      ),
    if (hasOnline)
      SettingsSegmentOption<String>(
        value: kSubtabGroupOnline,
        label: t.library_view_online,
      ),
  ];
}

List<SettingsSegmentOption<String>> _gamesSubtabOptions(AppModel appModel) {
  if (appModel.gamesModuleForm == GamesModuleForm.streamClient) {
    return <SettingsSegmentOption<String>>[
      _lastUsedOption(),
      SettingsSegmentOption<String>(
        value: kSubtabGameStream,
        label: t.game_stream_tab,
      ),
      if (appModel.gamesOffersExternalTexthooker)
        SettingsSegmentOption<String>(
          value: kSubtabGameTexthooker,
          label: t.texthooker,
        ),
    ];
  }
  return <SettingsSegmentOption<String>>[
    _lastUsedOption(),
    SettingsSegmentOption<String>(
      value: kSubtabGroupLibrary,
      label: t.game_library,
    ),
    if (StoreRestrictedCapability.externalDiscovery.isAvailable)
      SettingsSegmentOption<String>(
        value: kSubtabBrowseDiscover,
        label: t.library_view_discover,
      ),
  ];
}

List<SettingsSegmentOption<String>> _browseSubtabOptions(AppModel appModel) {
  final bool hasOnline = visibleOnlineSourcesDomains(
    appModel.moduleVisibility,
  ).isNotEmpty;
  final bool hasDiscover =
      StoreRestrictedCapability.externalDiscovery.isAvailable &&
      (appModel.moduleVisibility.isEnabled(ModuleId.books) ||
          appModel.moduleVisibility.isEnabled(ModuleId.manga) ||
          appModel.moduleVisibility.isEnabled(ModuleId.video) ||
          appModel.moduleVisibility.isEnabled(ModuleId.games));
  return <SettingsSegmentOption<String>>[
    _lastUsedOption(),
    if (hasDiscover)
      SettingsSegmentOption<String>(
        value: kSubtabBrowseDiscover,
        label: t.library_view_discover,
      ),
    if (hasOnline)
      SettingsSegmentOption<String>(
        value: kSubtabBrowseSources,
        label: t.media_import_segment_sources,
      ),
    SettingsSegmentOption<String>(
      value: kSubtabBrowseDownloads,
      label: t.nav_downloads,
    ),
  ];
}

List<SettingsSegmentOption<String>> _webSubtabOptions(AppModel appModel) {
  return <SettingsSegmentOption<String>>[
    _lastUsedOption(),
    SettingsSegmentOption<String>(
      value: kSubtabWebBrowse,
      label: t.web_hub_browse,
    ),
    if (browserExtensionInstallAvailableOn(defaultTargetPlatform))
      SettingsSegmentOption<String>(
        value: kSubtabWebExtension,
        label: t.nav_browser_extension,
      ),
  ];
}

SettingsSegmentedItem<String> _buildDefaultSubtabItem({
  required String id,
  required SubtabDomain domain,
  required ModuleId module,
  required HomeTab tab,
  required String title,
  required List<SettingsSegmentOption<String>> staticOptions,
  required List<SettingsSegmentOption<String>> Function(AppModel)
  optionsBuilder,
  required String Function(AppModel) defaultTokenOf,
  String? staticDefaultValue,
  bool dynamicDefault = false,
}) {
  return SettingsSegmentedItem<String>(
    id: id,
    title: title,
    subtitle: t.settings_navigation_default_subtab_hint,
    icon: homeNavItemFor(tab).icon,
    dropdown: true,
    defaultValue: dynamicDefault ? null : staticDefaultValue,
    defaultValueBuilder: dynamicDefault
        ? (SettingsContext ctx) => defaultTokenOf(ctx.appModel)
        : null,
    storedChoice: dynamicDefault
        ? SettingsStoredChoice(
            isStored: (SettingsContext ctx) =>
                ctx.appModel.hasStoredDefaultSubtab(domain),
            clear: (SettingsContext ctx) =>
                ctx.appModel.setDefaultSubtab(domain, null),
          )
        : null,
    visible: (SettingsContext ctx) =>
        ctx.appModel.moduleVisibility.isEnabled(module) &&
        optionsBuilder(ctx.appModel).length >= 3,
    options: staticOptions,
    optionsBuilder: (SettingsContext ctx) => optionsBuilder(ctx.appModel),
    selected: (SettingsContext ctx) {
      final List<SettingsSegmentOption<String>> options = optionsBuilder(
        ctx.appModel,
      );
      final String? stored = ctx.appModel.defaultSubtab(domain);
      if (stored != null &&
          options.any(
            (SettingsSegmentOption<String> opt) => opt.value == stored,
          )) {
        return stored;
      }
      return defaultTokenOf(ctx.appModel);
    },
    onChanged: (SettingsContext ctx, String token) async {
      await ctx.appModel.setDefaultSubtab(domain, token);
      ctx.refresh();
    },
  );
}
