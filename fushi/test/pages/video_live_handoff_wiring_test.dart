// The page gives its player to the mini-player and goes away. Whatever it has
// put on that player has to come off first, or the player calls a page that is
// gone. The page needs a whole app to be built, so this reads its source.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../helpers/source_guard.dart';
import 'video_fushi_page_source_corpus.dart';

const String _pagePath = 'lib/src/pages/implementations/video_fushi_page.dart';

String _read(String path) =>
    maskComments(File(path).readAsStringSync().replaceAll('\r\n', '\n'));

Set<String> _matches(String source, String pattern) => <String>{
  for (final RegExpMatch match in RegExp(
    pattern,
    multiLine: true,
  ).allMatches(source))
    match.group(1)!,
};

void main() {
  final Map<String, String> files = <String, String>{
    for (final String path in videoFushiPageFiles()) path: _read(path),
  };
  final String handoffPath = files.keys.singleWhere(
    (String path) => path.endsWith('live_handoff.part.dart'),
  );
  final String detach = methodBody(
    files[handoffPath]!,
    'void _letGoOfPlayer(VideoPlayerController controller)',
  );
  final String page = files[_pagePath]!;
  final String attached = files.entries
      .where((MapEntry<String, String> file) => file.key != handoffPath)
      .map((MapEntry<String, String> file) => file.value)
      .join('\n');

  test('every listener on the player is taken off', () {
    final Set<String> listeners = _matches(
      attached,
      r'\bcontroller\s*\.+\s*'
      r'(?:\w+\s*\.+\s*(?:removeListener\(\w+\)\s*\.+\s*)?)?'
      r'addListener\(\s*(\w+)',
    );
    expect(
      listeners,
      containsAll(<String>[
        '_promoteVideoReadyOnFirstFrame',
        '_syncWindowAspectRatioLock',
        '_onDolbyVisionColorsUnsupportedChanged',
        '_observeLiveVideoStats',
      ]),
      reason: 'the search has to find them to say anything',
    );
    // The ones that another method takes off, which is called here.
    const Map<String, List<String>> elsewhere = <String, List<String>>{
      '_observeLiveVideoStats': <String>['_detachLiveVideoStats();'],
      // The chapters and the companion remote name theirs just `listener`.
      'listener': <String>[
        '_detachControllerChapterListener();',
        '_unregisterVideoRemote();',
      ],
    };
    for (final String listener in listeners) {
      final List<String>? calls = elsewhere[listener];
      if (calls == null) {
        expect(
          _matches(detach, r'removeListener\(\s*(\w+)'),
          contains(listener),
          reason: '$listener stays on a player that left',
        );
        continue;
      }
      for (final String call in calls) {
        expect(detach, contains(call), reason: listener);
      }
    }
    expect(
      RegExp(
        r'\bcontroller\s*\.\s*addListener\(\s*listener\b',
      ).allMatches(attached),
      hasLength(2),
      reason: 'a third one needs a counterpart of its own above',
    );
  });

  test('every callback of the player is cleared', () {
    final Set<String> callbacks = _matches(
      attached,
      r'\bcontroller\s*\.+\s*(on[A-Z]\w*)\s*=(?!=)',
    );
    expect(
      callbacks,
      containsAll(<String>[
        'onPositionWrite',
        'onPlaybackError',
        'onResumeLive',
        'onLiveReopenFailed',
        'onExternalSeekNotified',
      ]),
    );
    expect(
      _matches(detach, r'\.\.(on[A-Z]\w*)\s*=\s*null'),
      containsAll(callbacks),
    );
    expect(detach, contains('..setOnCompleted(null)'));
    expect(detach, contains('ExternalMediaNavigation.instance.unregister('));
  });

  test('a page that gave its player away does not touch it any more', () {
    final String state = page.substring(
      page.indexOf('class _VideoFushiPageState '),
    );
    final String dispose = methodBody(state, 'void dispose()');
    final int letsGo = dispose.indexOf('if (_handedOffToMiniPlayer) {');
    expect(letsGo, greaterThanOrEqualTo(0));
    final int usesPlayer = dispose.indexOf(
      RegExp(r'_controller\?|_liveChat\?'),
    );
    expect(letsGo, lessThan(usesPlayer));
    expect(
      dispose.substring(letsGo, usesPlayer),
      allOf(contains('_controller = null;'), contains('_liveChat = null;')),
    );
    expect(
      compactCode(dispose),
      contains(
        'handedOverClient!=null&&!_handedOffToMiniPlayer){'
        '_releaseOwnedStreamClient(handedOverClient);',
      ),
      reason: 'the source of the stream goes with it',
    );
  });

  test('back hands the stream over before it would end it', () {
    final String back = methodBody(
      page,
      'Future<void> _handleBackOrExit() async',
    );
    final List<int> order = <int>[
      for (final String step in <String>[
        'if (_dismissTopForegroundLayer()) return;',
        'if (_leaveLiveOverlayLandscape()) return;',
        'if (_minimizeToMiniPlayer()) return;',
        '_exitVideoPage();',
      ])
        back.indexOf(step),
    ];
    expect(order, everyElement(greaterThanOrEqualTo(0)));
    expect(order, List<int>.of(order)..sort());
  });

  test('the channel in the mini-player is not asked for again', () {
    final String play = methodBody(page, 'Future<void> playTwitchLive(');
    final int expand = play.indexOf('miniPlayer.expand(');
    expect(expand, greaterThanOrEqualTo(0));
    expect(expand, lessThan(play.indexOf('twitchLaunchGate.run(')));
    expect(
      play.substring(0, expand),
      contains('minimized.playbackSource == hub.playbackSource'),
      reason: 'another video source has to take effect',
    );
  });

  // Naming a method of an extension makes a new closure each time, and no two
  // of them are equal: `removeListener` would find nothing to remove. Such a
  // listener has to be held in a field of the state.
  test('no listener is a method of an extension', () {
    final String parts = files.entries
        .where((MapEntry<String, String> file) => file.key != _pagePath)
        .map((MapEntry<String, String> file) => file.value)
        .join('\n');
    final Set<String> methods = _matches(
      parts,
      r'^  (?:void|Future<void>)\s+(_\w+)\(\)',
    );
    expect(methods, contains('_handleDiscNavigationChanged'));
    final Set<String> listeners = _matches(
      files.values.join('\n'),
      r'\b(?:add|remove)Listener\(\s*(\w+)\s*,?\s*\)',
    );
    expect(listeners, contains('_onDiscNavigationChanged'));
    expect(listeners.intersection(methods), <String>{
      // Only on notifiers of the page itself, which are disposed of with it.
      '_applyControlsVisibilityFromMediaKit',
    });
  });
}
