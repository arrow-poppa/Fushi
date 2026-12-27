// The workflow supplies the card from the approved M2 revision. Both scenes
// use the same offline streams, phone viewport, fonts and Fushi theme.
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show FontLoader, rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/i18n/strings.g.dart';
import 'package:fushi/src/focus/fushi_focus_controller.dart';
import 'package:fushi/src/media/video/twitch/twitch_channel_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_chat_emotes.dart';
import 'package:fushi/src/media/video/twitch/twitch_clips_pager.dart';
import 'package:fushi/src/media/video/twitch/twitch_embed_player_page.dart'
    show TwitchPlayerChannelHeader;
import 'package:fushi/src/media/video/twitch/twitch_feed_page.dart';
import 'package:fushi/src/media/video/twitch/twitch_following_tab.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_tab.dart';
import 'package:fushi/src/media/video/twitch/twitch_prefs.dart';
import 'package:fushi/src/media/video/twitch/twitch_stream_card.dart';
import 'package:fushi/src/media/video/twitch/twitch_strings.dart';
import 'package:fushi/src/media/video/twitch/twitch_theme.dart';
import 'package:fushi/src/media/video/video_apple_chrome.dart';
import 'package:fushi/src/media/video/video_chrome_colors.dart';
import 'package:fushi/src/media/video/video_live_chat_controller.dart';
import 'package:fushi/src/media/video/video_live_chat_emote.dart';
import 'package:fushi/src/media/video/video_live_chat_panel.dart';
import 'package:fushi/src/media/video/video_live_stats.dart';
import 'package:fushi/src/media/video/video_live_stats_overlay.dart';
import 'package:fushi/src/media/video/video_orientation_policy.dart';
import 'package:fushi/src/media/video/video_portrait_layout.dart';
import 'package:fushi/src/media/video/video_portrait_live_overlay.dart';
import 'package:fushi/src/models/theme_notifier.dart';
import 'package:fushi/src/utils/adaptive/adaptive_platform.dart';
import 'package:fushi/src/utils/components/fushi_design_tokens.dart';
import 'package:fushi/src/utils/components/fushi_typography.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_buttons.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_chips.dart';
import 'package:fushi/src/utils/components/glass/fushi_glass_scope.dart';
import 'package:fushi/src/utils/components/glass/fushi_icon.dart';
import 'package:fushi/src/utils/fushi_icons.dart';
import 'package:fushi_twitch/fushi_twitch.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_live_chat_emotes.dart';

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
  await _cacheSeed(key, width, height, index);
}

// Paints the fixture picture of [index] at [width]x[height] and caches it
// under [key].
Future<void> _cacheSeed(Object key, int width, int height, int index) async {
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

/// The emotes of the chat capture. The first two are Twitch's own, whose size it
/// does not say; `Snowfall` is drawn over the emote before it.
const _emotes = [
  ('LUL', 56, 56),
  ('PogChamp', 56, 56),
  ('cozyHype', 112, 56),
  ('Snowfall', 56, 56),
];

String _emoteUrl(String name) => 'https://preview.invalid/emote/$name';

/// The pictures of [_emotes], once [_paintEmotes] made them.
final _emoteServer = FakeEmoteServer();
final _emoteStore = _emoteServer.store();

/// Paints every emote: a face, two of them for the wide one, and flakes for the one
/// that goes on top.
Future<void> _paintEmotes() async {
  for (final (index, (name, width, height)) in _emotes.indexed) {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    if (name == 'Snowfall') {
      for (int i = 0; i < 9; i++) {
        canvas.drawCircle(
          Offset(6.0 + i * 23 % 48, 5.0 + i * 31 % 47),
          4,
          Paint()..color = const Color(0xffbfe6ff),
        );
      }
    } else {
      final skin = HSLColor.fromAHSL(1, 45.0 + index * 95, 0.85, 0.6).toColor();
      final ink = Paint()..color = const Color(0xff2b1d0e);
      for (double x = 28; x < width; x += 56) {
        canvas
          ..drawCircle(Offset(x, 28), 26, Paint()..color = skin)
          ..drawCircle(Offset(x - 9, 21), 4, ink)
          ..drawCircle(Offset(x + 9, 21), 4, ink)
          ..drawArc(Rect.fromLTRB(x - 14, 20, x + 14, 46), 0, 3.14, true, ink);
      }
    }
    final picture = recorder.endRecording();
    _emoteServer.emotes[_emoteUrl(name)] = FakeEmote([
      await picture.toImage(width, height),
    ]);
    picture.dispose();
  }
}

/// The emotes that the core reads from the other services.
final _thirdPartyEmotes = TwitchChatEmotes()
  ..byName = {
    for (final (name, width, height) in _emotes.skip(2))
      name: ThirdPartyEmote(
        id: name,
        name: name,
        url: _emoteUrl(name),
        width: width,
        height: height,
        zeroWidth: name == 'Snowfall',
      ),
  };

Future<void> _fonts(String family, List<String> paths) async {
  final loader = FontLoader(family);
  for (final path in paths) {
    loader.addFont(
      Future.value(ByteData.sublistView(File(path).readAsBytesSync())),
    );
  }
  await loader.load();
}

// ── Live and Clips tabs ──────────────────────────────────────────────────

final _now = DateTime.utc(2026, 12, 22, 12);

const _clipTitles = [
  'Snowfall over the square',
  'Sunset on the pier',
  'Street musician duet',
];

TwitchUser _previewUser(int i) => TwitchUser.fromJson({
  'id': '$i',
  'login': _data[i].$1.toLowerCase(),
  'displayName': _data[i].$1,
  'broadcasterType': i == 2 ? '' : 'partner',
  'profileImageUrl': _url(i, true),
  'offlineImageUrl': _url((i + 3) % _data.length, false),
});

TwitchChannel _previewChannel(int i) => TwitchChannel.fromJson({
  'broadcasterId': '$i',
  'isBrandedContent': i == 0,
  'contentClassificationLabels': [if (i == 1) 'MatureGame'],
});

List<TwitchStream> _liveStreams() => [
  for (int i = 0; i < _data.length; i++)
    TwitchStream.fromJson({
      'id': 's$i',
      'userId': '$i',
      'userLogin': _data[i].$1.toLowerCase(),
      'userName': _data[i].$1,
      'title': _data[i].$2,
      'gameName': _data[i].$3,
      'language': _data[i].$4,
      'tags': [
        _data[i].$5,
        if (i == 0) 'NightWalk',
        if (i == 1) ...['Studio', 'Q&A'],
      ],
      'viewerCount': _data[i].$6,
      'thumbnailUrl': _url(i, false),
    }),
];

/// A channel of the "From channels you follow" strip: live, or offline since
/// [endedAgo].
TwitchFollowedCarouselItem _followedItem(int i, {Duration? endedAgo}) {
  final row = _data[i];
  final login = row.$1.toLowerCase();
  return TwitchFollowedCarouselItem.fromJson({
    'user': {
      'id': '$i',
      'login': login,
      'displayName': row.$1,
      'broadcasterType': 'partner',
      'profileImageUrl': _url(i, true),
      'offlineImageUrl': _url((i + 3) % _data.length, false),
    },
    'channel': {
      'broadcasterId': '$i',
      'broadcasterLogin': login,
      'broadcasterName': row.$1,
      'title': row.$2,
    },
    if (endedAgo == null)
      'stream': {
        'id': 's$i',
        'userId': '$i',
        'userLogin': login,
        'userName': row.$1,
        'title': row.$2,
        'viewerCount': row.$6,
        'thumbnailUrl': _url(i, false),
      }
    else
      'lastStream': {
        'startedAt': _now
            .subtract(endedAgo + const Duration(hours: 3))
            .toIso8601String(),
        'durationSeconds': 3 * 3600,
      },
  });
}

TwitchClip _previewClip(int i) {
  final id = 'Clip${String.fromCharCode(65 + i)}';
  return TwitchClip.fromJson({
    'id': id,
    'url': 'https://clips.twitch.tv/$id',
    'broadcasterId': '$i',
    'broadcasterName': _data[i].$1,
    'gameId': '${i + 1}',
    'title': _clipTitles[i],
    'viewCount': const [15200, 8900, 4300][i],
    'thumbnailUrl': _url(i, false),
  });
}

/// The app shell of a capture: the Fushi theme in [brightness] around [body],
/// inside the boundary [key] that is captured. [glass] is the Apple design at
/// the glass quality the app starts with.
Widget _previewApp(
  Brightness brightness,
  Key key,
  Widget body, {
  bool glass = false,
}) {
  final scheme = buildFushiColorScheme(
    seedColor: kFushiDefaultSeed,
    brightness: brightness,
  );
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: buildFushiThemeData(
      scheme: scheme,
      textTheme: FushiTypeScale.buildTextTheme(
        const TextStyle(
          fontFamily: 'FeedPreview',
          fontFamilyFallback: ['FeedPreviewSymbols'],
        ),
      ),
      glass: glass ? FushiGlassMaterial.defaultTier : FushiGlassMaterial.off,
      glassDesign: glass,
    ).copyWith(platform: TargetPlatform.android),
    home: RepaintBoundary(
      key: key,
      child: FushiGlassScope(
        child: FushiFocusRoot(
          child: Scaffold(backgroundColor: scheme.surface, body: body),
        ),
      ),
    ),
  );
}

Widget _liveScene(Brightness brightness, Key key) => _previewApp(
  brightness,
  key,
  TwitchLiveDiscoveryView(
    clock: () => _now,
    fetchStreams: (_) async => TwitchPage(_liveStreams(), null),
    fetchCategories: () async => TwitchPage([
      for (final (id, name) in [
        ('1', 'Travel & Outdoors'),
        ('2', 'Just Chatting'),
        ('3', 'Art'),
        ('4', 'Music'),
      ])
        TwitchCategory.fromJson({'id': id, 'name': name}),
    ], null),
    fetchUsers: (ids) async => [
      for (final id in ids) _previewUser(int.parse(id)),
    ],
    fetchChannels: (ids) async => [
      for (final id in ids) _previewChannel(int.parse(id)),
    ],
    fetchFollowedCarousel: () async => [
      _followedItem(0),
      _followedItem(1),
      _followedItem(2, endedAgo: const Duration(hours: 22)),
      _followedItem(3, endedAgo: const Duration(days: 3)),
    ],
    selectedCategory: null,
    onCategoryChanged: (_) {},
    onPlay: (_, _) {},
    onProfile: (_) {},
    headerSlivers: [
      SliverToBoxAdapter(
        child: TwitchFeedTabs(
          tab: TwitchFeedTab.live,
          onSelected: (_) {},
          onTools: () {},
        ),
      ),
    ],
  ),
);

Widget _clipsScene(Brightness brightness, Key key) => _previewApp(
  brightness,
  key,
  TwitchClipsPager(
    // A still capture: the first frame of the clip, nothing plays.
    active: false,
    categories: () async => TwitchPage([
      for (final (id, name) in [
        ('1', 'Travel & Outdoors'),
        ('2', 'Just Chatting'),
        ('3', 'Art'),
      ])
        TwitchCategory.fromJson({'id': id, 'name': name}),
    ], null),
    clips: (gameId, cursor, window) async =>
        TwitchPage([_previewClip(int.parse(gameId) - 1)], null),
    fetchUsers: (ids) async => [
      for (final id in ids) _previewUser(int.parse(id)),
    ],
    fetchLiveStreams: (ids) async => [
      for (final id in ids)
        if (id == '0')
          TwitchStream.fromJson({
            'id': 's0',
            'userId': '0',
            'userLogin': _data[0].$1.toLowerCase(),
            'viewerCount': _data[0].$6,
          }),
    ],
    embedBuilder: (_, _, _) => const SizedBox.shrink(),
    topChrome: TwitchFeedTabs(
      tab: TwitchFeedTab.clips,
      overVideo: true,
      onSelected: (_) {},
      onTools: () {},
    ),
  ),
);

// ── Portrait live chat ───────────────────────────────────────────────────

/// What the chat of the capture says: seconds after 20:24, sender, colour,
/// message, and who it answers.
const List<(int, String, String?, String, String?)> _chatLines = [
  (3, 'wanderlena', '#FF69B4', 'good evening from Porto', null),
  (
    7,
    'Kieselstein_42',
    '#1E90FF',
    'the lights on that bridge look unreal tonight, is it always this quiet '
        'on a weekday?',
    null,
  ),
  (11, 'tomasz_k', '#9ACD32', 'first time here, love the vibe', null),
  (16, 'nightowl_jo', '#0000FF', 'which camera are you using?', null),
  (22, 'MiraLive', '#FF4500', 'that reflection PogChamp', null),
  (
    29,
    'paulacozinha',
    '#DAA520',
    'I was there last December and the roasted almonds next to the church '
        'were the best thing I ate all week',
    null,
  ),
  (34, 'bergziege', null, 'servus zusammen', null),
  (
    41,
    'cafecomlu',
    '#8A2BE2',
    '@nightowl_jo it is a small mirrorless with a 35mm lens, the setup is in '
        'the panels below',
    'nightowl_jo',
  ),
  (47, 'nightowl_jo', '#0000FF', 'oh nice, thank you!', null),
  (52, 'old_harbour', '#2E8B57', 'turn left at the fountain LUL', null),
  (
    63,
    'louetcie',
    '#5F9EA0',
    'the choir starts at nine in front of the town hall, you should make it '
        'if you walk along the river',
    null,
  ),
  (68, 'marcostudio', '#D2691E', 'cozyHype listen to that accordion', null),
  (74, 'snowy_pines', '#00FF7F', 'snow later? PogChamp Snowfall', null),
  (
    81,
    'Kieselstein_42',
    '#1E90FF',
    'forecast says after midnight, just a few centimetres',
    null,
  ),
  (88, 'wanderlena', '#FF69B4', 'cozy stream, thanks for taking us', null),
];

/// [text] the way the chat service sends it: mentions and its own emotes are pieces
/// of their own, other emotes are words.
List<Map<String, String>> _chatFragments(String text) {
  final fragments = <Map<String, String>>[];
  text.splitMapJoin(
    RegExp(r'@\w+|\b(?:LUL|PogChamp)\b'),
    onMatch: (match) {
      final piece = match[0]!;
      fragments.add(
        piece.startsWith('@')
            ? {'type': 'mention', 'text': piece}
            : {
                'type': 'emote',
                'id': piece,
                'name': piece,
                'url': _emoteUrl(piece),
              },
      );
      return piece;
    },
    onNonMatch: (piece) {
      if (piece.isNotEmpty) fragments.add({'type': 'text', 'text': piece});
      return piece;
    },
  );
  return fragments;
}

List<TwitchChatEntry> _chatEntries() => [
  for (final (i, (second, name, color, text, answers)) in _chatLines.indexed)
    TwitchChatEntry(
      NormalizedChatMessage.fromJson({
        'id': 'm$i',
        'displayName': name,
        'color': ?color,
        'text': text,
        'fragments': _chatFragments(text),
        if (answers != null)
          'reply': {'parentMessageId': 'm3', 'parentUserLogin': answers},
        // The core reports UTC; the chat shows the time of the device.
        'receivedAtMs': DateTime(
          2026,
          12,
          22,
          20,
          24,
          second,
        ).millisecondsSinceEpoch,
      }),
      0,
      emotes: _thirdPartyEmotes,
    ),
];

/// A connected live chat that stands still.
final class _PreviewChat extends VideoLiveChatController {
  @override
  final List<LiveChatEntry> messages = _chatEntries();
  @override
  final ValueNotifier<int?> position = ValueNotifier<int?>(0);
  @override
  String get videoId => 'twitch:live:preview';
  @override
  LiveChatStatus get status => LiveChatStatus.ready;
  @override
  bool get probeFailed => false;
  @override
  int get positionMs => 0;
  @override
  bool get realtime => true;
  @override
  bool get canSend => true;
  @override
  int? get viewerCount => 32000;
  @override
  void attachViewer() {}
  @override
  void detachViewer() {}
  @override
  void retry() {}

  @override
  void dispose() {
    position.dispose();
    super.dispose();
  }
}

VideoPortraitLiveAction _stripButton(String name, IconData icon) =>
    (key: ValueKey('strip-$name'), icon: icon, tooltip: name, onPressed: () {});

/// The whole phone screen of a live channel, put together as the player page
/// does it: the video strip with its controls showing, the channel bar, the
/// chat and the composer.
Widget _portraitLiveScene(
  Brightness brightness,
  Key key,
  _PreviewChat chat, {
  required bool glass,
  required bool stats,
}) => _previewApp(
  brightness,
  key,
  Builder(
    builder: (context) => VideoPortraitLayout(
      kind: VideoPortraitLayoutKind.stacked,
      videoAspectRatio: 16 / 9,
      stripResize: VideoPortraitStripResize(
        onChanged: (_) {},
        onEnd: () {},
        onCancel: () {},
        onReset: () {},
        label: TwitchText.resizeVideo,
        color: Theme.of(
          context,
        ).colorScheme.onSurfaceVariant.withValues(alpha: 0.7),
        background: VideoLiveChatPanel.surfaceColor(
          context,
          colorScheme: Theme.of(context).colorScheme,
          realtime: true,
        ),
      ),
      video: Stack(
        fit: StackFit.expand,
        children: [
          TwitchThumbnail(source: (_, _) => _url(0, false)),
          if (stats)
            VideoLiveStatsOverlay(
              // Two buttons at the top end, the window and the stats buttons at
              // the bottom end.
              margin: VideoPortraitLiveOverlay.cardMarginFor(
                topActions: 2,
                bottomActions: 2,
              ),
              view: const VideoLiveStatsView(
                quality: '1080p60 (source)',
                width: 1920,
                height: 1080,
                framesPerSecond: 60,
                bitrate: 6240000,
                averageBitrate: 6110000,
                bufferedSeconds: 4.2,
                latencySeconds: 7.8,
                decoderDroppedFrames: 0,
                bufferEmpties: 1,
                minutesWatched: 12,
              ),
            ),
          VideoPortraitLiveOverlay(
            apple: videoAppleChrome(context),
            back: _stripButton('Back', Icons.arrow_back),
            actions: [
              _stripButton('Quality', FushiIcons.highQuality),
              _stripButton('Player settings', Icons.tune),
            ],
            bottomActions: [
              _stripButton('Mini window', FushiIcons.pictureInPicture),
              _stripButton(
                TwitchText.liveStats,
                FushiIcons.resolve(FushiIcons.info, filled: stats),
              ),
            ],
            fullscreen: _stripButton('Fullscreen', FushiIcons.fullscreen),
            status: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const TwitchLiveBadge(),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    TwitchText.viewers(
                      twitchFormatCompactCount(context, chat.viewerCount!),
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: videoChromeNeutralForeground,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      pane: (insets) => LayoutBuilder(
        builder: (context, box) => VideoLiveChatPanel(
          chat: chat,
          emoteStore: _emoteStore,
          width: box.maxWidth,
          colorScheme: Theme.of(context).colorScheme,
          safeAreaInsets: EdgeInsets.only(bottom: insets.bottom),
          fontSize: context.fushiType.bodyMedium.fontSize ?? 14,
          fontFamily: 'FeedPreview',
          headerBanner: TwitchThemeScope(
            child: TwitchPlayerChannelHeader(
              info: TwitchPlayerChannelInfo(
                login: _data[0].$1,
                displayName: _data[0].$1,
                title: _data[0].$2,
                category: _data[0].$3,
                viewerCount: chat.viewerCount,
                avatarUrl: _url(0, true),
                isPartner: true,
              ),
              onTap: () {},
            ),
          ),
          onLookup: (_, _, _) {},
        ),
      ),
    ),
  ),
  glass: glass,
);

/// The fonts only the portrait capture needs: the player's Material icons,
/// their Apple counterparts, and the arrow of a reply, which Roboto may lack.
Future<void> _portraitFonts() async {
  final root = Platform.environment['FLUTTER_ROOT']!;
  await _fonts('MaterialIcons', [
    '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ]);
  final apple = FontLoader('packages/cupertino_icons/CupertinoIcons')
    ..addFont(
      rootBundle.load('packages/cupertino_icons/assets/CupertinoIcons.ttf'),
    );
  await apple.load();
  // The emoji font draws the arrow as a filled tile, but it is always here.
  const plain = '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf';
  const emoji =
      '../third_party/m_extension_server/upstream_src/AndroidCompat/src/main/'
      'resources/font/NotoSans/NotoEmoji-VariableFont_wght.ttf';
  await _fonts('FeedPreviewSymbols', [
    File(plain).existsSync() ? plain : emoji,
  ]);
}

/// The network pictures the pumped scene asks for, with the number of the
/// fixture each one stands for. Emotes are not among them: see [_paintEmotes].
List<(ResizeImage, int)> _networkImages(WidgetTester tester) {
  final images = <(ResizeImage, int)>[];
  for (final image in tester.widgetList<Image>(find.byType(Image))) {
    final provider = image.image;
    if (provider is! ResizeImage) continue;
    final source = provider.imageProvider;
    if (source is! NetworkImage) continue;
    images.add((provider, int.parse(Uri.parse(source.url).pathSegments.first)));
  }
  return images;
}

/// Pumps [scene] twice: the first pass shows which pictures it needs (and at
/// which sizes), the second shows it with every one of them seeded. The sizes
/// are read from the laid-out tree, so a layout change cannot leave a
/// placeholder in the capture unnoticed.
Future<void> _pumpSeeded(WidgetTester tester, Widget Function() scene) async {
  // Before the first pass: the chat shows an emote that failed as text.
  if (_emoteServer.emotes.isEmpty) await tester.runAsync(_paintEmotes);
  await tester.pumpWidget(scene());
  await tester.pumpAndSettle();
  final needed = _networkImages(tester);
  expect(needed, isNotEmpty);
  await tester.runAsync(() async {
    for (final (provider, index) in needed) {
      final key = await provider.obtainKey(ImageConfiguration.empty);
      await _cacheSeed(key, provider.width!, provider.height!, index);
    }
  });
  // A fresh tree resolves the seeded pictures instead of the failed requests.
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpWidget(scene());
  await tester.pumpAndSettle();
  expect(find.byType(RawImage), findsNWidgets(_networkImages(tester).length));
  for (final raw in tester.widgetList<RawImage>(find.byType(RawImage))) {
    expect(raw.image, isNotNull);
  }
  for (final element in find.byType(LiveChatEmotePicture).evaluate()) {
    final emote = (element.widget as LiveChatEmotePicture).emote;
    expect(
      find.descendant(
        of: find.byElementPredicate((e) => identical(e, element)),
        matching: find.byType(CustomPaint),
      ),
      paintsExactlyCountTimes(#drawImageRect, 1 + emote.overlays.length),
      reason: emote.name,
    );
  }
}

Future<void> _capture(WidgetTester tester, Key key, String name) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final file = File('build/twitch-feed/$name.png');
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes!.buffer.asUint8List());
  });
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
                              : TwitchFollowingView(
                                  fetchStreams: (_) async =>
                                      TwitchPage(streams, null),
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
                                  onPlay: (_, _) {},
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
                onPlayLive: (_, _, _, _) async {},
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

  for (final brightness in Brightness.values) {
    testWidgets('Twitch live tab ${brightness.name}', (tester) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(720, 1600);
      addTearDown(tester.view.reset);
      const key = ValueKey('live-capture');
      await _pumpSeeded(tester, () => _liveScene(brightness, key));
      expect(find.text('From channels you follow'), findsOneWidget);
      expect(find.text('Streamed 22h ago'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('twitch-large-live-card-nordlicht')),
        findsOneWidget,
      );
      await _capture(tester, key, 'live-${brightness.name}');
    });

    testWidgets('Twitch clips tab ${brightness.name}', (tester) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(720, 1600);
      addTearDown(tester.view.reset);
      const key = ValueKey('clips-capture');
      await _pumpSeeded(tester, () => _clipsScene(brightness, key));
      expect(find.text('Snowfall over the square'), findsOneWidget);
      expect(find.text('LIVE'), findsOneWidget);
      await _capture(tester, key, 'clips-${brightness.name}');
    });
  }

  group('Twitch portrait live chat', () {
    setUpAll(_portraitFonts);

    for (final (name, brightness, glass, stats) in [
      ('dark', Brightness.dark, false, false),
      ('apple-dark', Brightness.dark, true, false),
      ('light', Brightness.light, false, false),
      ('dark-stats', Brightness.dark, false, true),
      ('apple-dark-stats', Brightness.dark, true, true),
    ]) {
      testWidgets(name, (tester) async {
        tester.view.devicePixelRatio = 2;
        tester.view.physicalSize = const Size(720, 1600);
        // The status bar and the gesture bar, 24 and 16 high.
        tester.view.padding = const FakeViewPadding(top: 48, bottom: 32);
        addTearDown(tester.view.reset);
        final chat = _PreviewChat();
        addTearDown(chat.dispose);
        const key = ValueKey('portrait-live-chat-capture');
        await _pumpSeeded(
          tester,
          () => _portraitLiveScene(
            brightness,
            key,
            chat,
            glass: glass,
            stats: stats,
          ),
        );
        expect(find.text('LIVE'), findsOneWidget);
        expect(find.text('32K viewers'), findsOneWidget);
        expect(find.text('HLS Latency'), stats ? findsOneWidget : findsNothing);
        expect(find.text(t.video_live_chat_input_hint), findsOneWidget);
        expect(find.textContaining('20:25', findRichText: true), findsWidgets);
        // Twitch's own, a wide one from 7TV, and one drawn over another.
        for (final emote in ['LUL', 'cozyHype', 'PogChamp Snowfall']) {
          expect(
            find.byWidgetPredicate(
              (w) => w is LiveChatEmotePicture && w.label == emote,
            ),
            findsOneWidget,
          );
        }
        // More messages than fit, so no gap is left above the oldest one.
        final list = tester.widget<ListView>(
          find.byKey(const ValueKey('video-live-chat-list')),
        );
        expect(list.controller!.position.maxScrollExtent, greaterThan(0));
        await _capture(tester, key, 'portrait-live-chat-$name');
      });
    }
  });
}

final class _PreviewChannelDataSource implements TwitchChannelDataSource {
  const _PreviewChannelDataSource(this._data);
  final TwitchChannelPageData _data;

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
}
