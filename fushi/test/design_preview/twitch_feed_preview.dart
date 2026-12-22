// The workflow supplies the card from the approved M2 revision. Both scenes
// use the same offline streams, phone viewport, fonts and Fushi theme.
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/focus/fushi_focus_controller.dart';
import 'package:fushi/src/media/video/twitch/twitch_channel_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_feed_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/models/theme_notifier.dart';
import 'package:fushi/src/utils/components/fushi_design_tokens.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_chips.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

const _data = [
  (
    'nordlicht',
    'Night walk through the old town and the Christmas markets',
    'Travel & Outdoors',
    'de',
    'Berlin',
    26600,
  ),
  ('MiraLive', 'Painting the evening sky', 'Art', 'en', 'Creative', 23100),
  (
    'louetcie',
    'On explore la côte ensemble',
    'Just Chatting',
    'fr',
    'Voyage',
    13300,
  ),
  (
    'MarcoStudio',
    'Musica dal vivo in terrazza',
    'Music',
    'it',
    'Acoustic',
    9300,
  ),
  ('cafecomlu', 'Caminhada ao pôr do sol', 'IRL', 'pt', 'Brasil', 3200),
  ('LuzDelSur', 'Charlamos en el camino', 'Just Chatting', 'es', 'Viajes', 812),
  ('citylights', 'Late night photo club', 'Photography', 'en', 'Street', 517),
];

String _url(int index, bool avatar) =>
    'https://preview.invalid/$index/${avatar ? 'avatar' : 'live'}';

// Prime only the fixture URLs, using the actual Image.network resize keys.
// A missing key fails the preview instead of silently capturing a placeholder.
Future<void> _seedImage(
  int index,
  double logicalWidth, {
  bool avatar = false,
}) async {
  final width = (logicalWidth * 2).ceil();
  final height = avatar ? width : (logicalWidth * 2 * 9 / 16).ceil();
  final key = await ResizeImage.resizeIfNeeded(
    width,
    height,
    NetworkImage(_url(index, avatar)),
  ).obtainKey(ImageConfiguration.empty);
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..scale(width / 160, height / 90);
  final hue = (220.0 + index * 67) % 360;
  Color tone(double offset, double light) =>
      HSLColor.fromAHSL(1, (hue + offset) % 360, 0.58, light).toColor();
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, 160, 90),
    Paint()
      ..shader = ui.Gradient.linear(
        Offset.zero,
        const Offset(15, 90),
        [tone(0, 0.26), tone(54, 0.64), tone(145, 0.81)],
        const [0, 0.55, 1],
      ),
  );
  canvas.drawCircle(
    Offset(113.0 - index * 9, 24.0 + index * 3),
    12,
    Paint()..color = const Color(0xffffebba),
  );
  for (int layer = 0; layer < 3; layer++) {
    final hills = Path()..moveTo(0, 90);
    for (int x = 0; x <= 160; x += 16) {
      hills.lineTo(
        x.toDouble(),
        (32 + layer * 15 + (x * (index + 2) + layer * 9) % 23).toDouble(),
      );
    }
    canvas.drawPath(
      hills
        ..lineTo(160, 90)
        ..close(),
      Paint()..color = tone(layer * 6.0, 0.36 - layer * 0.12),
    );
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  imageCache.putIfAbsent(
    key,
    () => OneFrameImageStreamCompleter(
      SynchronousFuture(ImageInfo(image: image)),
    ),
  );
}

Future<void> _fonts(String family, List<String> paths) async {
  final loader = FontLoader(family);
  for (final path in paths) {
    loader.addFont(
      Future.value(ByteData.sublistView(File(path).readAsBytesSync())),
    );
  }
  await loader.load();
}

void registerTwitchFeedPreview(Widget Function(TwitchStream) oldCard) {
  setUpAll(() async {
    final root = Platform.environment['FLUTTER_ROOT']!;
    await _fonts('FeedPreview', [
      for (final weight in ['Regular', 'Medium', 'Bold'])
        '$root/bin/cache/artifacts/material_fonts/Roboto-$weight.ttf',
    ]);
    await _fonts('FushiSymbols', ['assets/icon_fonts/FushiSymbolsRounded.ttf']);
    await _fonts('FushiSymbolsFilled', [
      'assets/icon_fonts/FushiSymbolsRoundedFilled.ttf',
    ]);
  });

  for (final brightness in Brightness.values) {
    for (final before in [true, false]) {
      final name = '${brightness.name}-${before ? 'before' : 'after'}';
      testWidgets('Twitch feed $name', (tester) async {
        tester.view.devicePixelRatio = 2;
        tester.view.physicalSize = const Size(720, 1600);
        addTearDown(tester.view.reset);
        final streams = List.generate(_data.length, (i) {
          final row = _data[i];
          return TwitchStream.fromJson({
            'userId': '$i',
            'userName': row.$1,
            'title': row.$2,
            'gameName': row.$3,
            'language': row.$4,
            'tags': [
              row.$5,
              if (i == 0) 'NightWalk',
              if (i == 1) ...['Studio', 'Q&A'],
            ],
            'viewerCount': row.$6,
            'thumbnailUrl': _url(i, false),
          });
        });
        await tester.runAsync(() async {
          for (int i = 0; i < streams.length; i++) {
            await _seedImage(i, before ? 328.0 : (360 - 30 - 4) * 0.33);
            if (!before) await _seedImage(i, 17, avatar: true);
          }
        });
        const key = ValueKey('capture');
        final scheme = buildFushiColorScheme(
          seedColor: kFushiDefaultSeed,
          brightness: brightness,
        );
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: buildFushiThemeData(
              scheme: scheme,
              textTheme: FushiTypeScale.buildTextTheme(
                const TextStyle(fontFamily: 'FeedPreview'),
              ),
            ).copyWith(platform: TargetPlatform.android),
            home: RepaintBoundary(
              key: key,
              child: FushiFocusRoot(
                child: Scaffold(
                  // The isolated preview has no app shell behind its Scaffold.
                  backgroundColor: scheme.surface,
                  body: Padding(
                    padding: EdgeInsets.symmetric(horizontal: before ? 12 : 0),
                    child: Column(
                      children: [
                        if (before)
                          Row(
                            children: [
                              Expanded(
                                child: SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  child: Row(
                                    children: [
                                      for (final title in [
                                        'Top streams',
                                        'Following',
                                        'Categories',
                                        'Find channels',
                                        'Find categories',
                                      ])
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            right: 6,
                                          ),
                                          child: FushiFilterChip(
                                            label: Text(title),
                                            selected: title == 'Following',
                                            onSelected: (_) {},
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                              FushiIconButtonControl(
                                tooltip: 'Refresh',
                                icon: const FushiIcon(FushiIcons.refresh),
                                onPressed: () {},
                              ),
                              FushiIconButtonControl(
                                tooltip: 'Twitch settings',
                                icon: const FushiIcon(FushiIcons.settings),
                                onPressed: () {},
                              ),
                            ],
                          )
                        else
                          TwitchFeedTabs(
                            tab: TwitchFeedTab.following,
                            languages: const <String>[],
                            onOpenLanguages: () {},
                            onSelected: (_) {},
                            onTools: () {},
                          ),
                        if (before)
                          TwitchLanguageFilters(
                            selected: const {},
                            onChanged: (_) {},
                          ),
                        Expanded(
                          child: before
                              ? ListView.builder(
                                  padding: const EdgeInsets.only(
                                    top: 8,
                                    bottom: 100,
                                  ),
                                  itemCount: streams.length,
                                  itemBuilder: (_, i) => Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      4,
                                      0,
                                      4,
                                      14,
                                    ),
                                    child: oldCard(streams[i]),
                                  ),
                                )
                              : TwitchLiveList(
                                  fetch: (_) async => TwitchPage(streams, null),
                                  fetchUsers: (ids) async => [
                                    for (final id in ids)
                                      TwitchUser.fromJson({
                                        'id': id,
                                        'broadcasterType': id == '2'
                                            ? ''
                                            : 'partner',
                                        'profileImageUrl': _url(
                                          int.parse(id),
                                          true,
                                        ),
                                      }),
                                  ],
                                  onPlay: (_) {},
                                  onProfile: (_) {},
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (!before) {
          final mouse = await tester.createGesture(
            kind: ui.PointerDeviceKind.mouse,
          );
          await mouse.addPointer(
            location: tester.getCenter(find.byType(TwitchStreamCard).at(1)),
          );
          addTearDown(mouse.removePointer);
          await tester.pumpAndSettle();
        }
        expect(find.byType(RawImage), findsWidgets);
        for (final raw in tester.widgetList<RawImage>(find.byType(RawImage))) {
          expect(raw.image, isNotNull);
        }
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(key),
        );
        await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          image.dispose();
          final file = File('build/twitch-feed/$name.png');
          file.parent.createSync(recursive: true);
          file.writeAsBytesSync(bytes!.buffer.asUint8List());
        });
      });
    }
  }

  for (final brightness in Brightness.values) {
    testWidgets('Twitch channel ${brightness.name}', (tester) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(720, 1600);
      addTearDown(tester.view.reset);

      final TwitchChannelPageData channelData = TwitchChannelPageData.fromJson({
        'user': {
          'id': '0',
          'login': 'nordlicht',
          'displayName': 'nordlicht',
          'broadcasterType': 'partner',
          'description': 'Evening walks, photography & language chats.',
          'profileImageUrl': '',
          'offlineImageUrl': '',
          'createdAt': '2020-05-01T00:00:00Z',
        },
        'channel': {
          'broadcasterId': '0',
          'broadcasterLogin': 'nordlicht',
          'broadcasterName': 'nordlicht',
          'language': 'de',
          'gameId': '509658',
          'gameName': 'Travel & Outdoors',
          'title': 'Night walk through the old town and the Christmas markets',
          'tags': ['German', 'Berlin', 'NightWalk'],
        },
        'stream': {
          'id': 's0',
          'userId': '0',
          'userLogin': 'nordlicht',
          'userName': 'nordlicht',
          'gameId': '509658',
          'gameName': 'Travel & Outdoors',
          'title': 'Night walk through the old town and the Christmas markets',
          'viewerCount': 26600,
          'language': 'de',
          'thumbnailUrl': '',
        },
        'isLive': true,
        'following': {'following': true},
        'followerCount': 1420000,
        'recentVideos': [
          {
            'id': '1001',
            'userId': '0',
            'userLogin': 'nordlicht',
            'userName': 'nordlicht',
            'title': 'Winter evening stroll · Full VOD',
            'durationSeconds': 9800,
            'viewCount': 48200,
            'url': 'https://www.twitch.tv/videos/1001',
            'thumbnailUrl': '',
          },
          {
            'id': '1002',
            'userId': '0',
            'userLogin': 'nordlicht',
            'userName': 'nordlicht',
            'title': 'Cafe Q&A & street lenses',
            'durationSeconds': 3200,
            'viewCount': 19400,
            'url': 'https://www.twitch.tv/videos/1002',
            'thumbnailUrl': '',
          },
        ],
        'featuredClips': [
          {
            'id': 'ClipA',
            'title': 'Snowfall over the square',
            'creatorName': 'MiraLive',
            'viewCount': 15200,
            'durationSeconds': 28.0,
            'url': 'https://clips.twitch.tv/ClipA',
            'thumbnailUrl': '',
            'isFeatured': true,
          },
          {
            'id': 'ClipB',
            'title': 'Street musician duet',
            'creatorName': 'MarcoStudio',
            'viewCount': 8900,
            'durationSeconds': 19.0,
            'url': 'https://clips.twitch.tv/ClipB',
            'thumbnailUrl': '',
            'isFeatured': true,
          },
        ],
        'categories': [
          {'id': '1', 'name': 'Travel & Outdoors', 'boxArtUrl': ''},
          {'id': '2', 'name': 'Just Chatting', 'boxArtUrl': ''},
          {'id': '3', 'name': 'Photography', 'boxArtUrl': ''},
        ],
        'schedule': [],
      });

      const key = ValueKey('channel-capture');
      final scheme = buildFushiColorScheme(
        seedColor: kFushiDefaultSeed,
        brightness: brightness,
      );
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildFushiThemeData(
            scheme: scheme,
            textTheme: FushiTypeScale.buildTextTheme(
              const TextStyle(fontFamily: 'FeedPreview'),
            ),
          ).copyWith(platform: TargetPlatform.android),
          home: RepaintBoundary(
            key: key,
            child: FushiFocusRoot(
              child: TwitchChannelPage(
                gate: () => true,
                login: 'nordlicht',
                dataSource: _PreviewChannelDataSource(channelData),
                onPlayLive: (_, _, _) async {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(key),
      );
      await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 2);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        final file = File('build/twitch-feed/channel-${brightness.name}.png');
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(bytes!.buffer.asUint8List());
      });
    });
  }
}

final class _PreviewChannelDataSource implements TwitchChannelDataSource {
  const _PreviewChannelDataSource(this._data);
  final TwitchChannelPageData _data;

  @override
  bool get hasFollowScope => true;
  @override
  Future<TwitchChannelPageData> loadChannelPage(String login) async => _data;
  @override
  Future<TwitchPage<TwitchVod>> videos(String userId, {String? cursor}) async =>
      TwitchPage(_data.recentVideos, null);
  @override
  Future<TwitchPage<TwitchClip>> clips(
    String broadcasterId, {
    String? cursor,
  }) async => TwitchPage(_data.featuredClips, null);
  @override
  Future<TwitchPage<TwitchScheduleSegment>> schedule(
    String broadcasterId, {
    String? cursor,
  }) async => TwitchPage(_data.schedule, null);
  @override
  Future<void> follow(String broadcasterId) async {}
  @override
  Future<void> unfollow(String broadcasterId) async {}
}
