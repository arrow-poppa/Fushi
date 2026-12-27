import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/models/preference_keys.dart';
import 'package:fushi/src/models/preferences_repository.dart';
import 'package:fushi_core/fushi_core.dart';

import '../helpers/source_guard.dart';
import 'video_fushi_page_source_corpus.dart';

/// The line between the player and the live chat, which the user drags: what is
/// remembered of it, and how the player page uses it. The page cannot be
/// mounted here (libmpv); the handle and the portrait layout have their own
/// widget tests (`video_split_handle_test.dart`,
/// `video_portrait_live_chat_test.dart`).
void main() {
  test('both sizes are remembered, and 0 until they are set', () async {
    expect(
      kKnownPreferenceKeys,
      containsAll(<String>[
        'video_portrait_strip_fraction',
        'video_live_chat_width',
      ]),
    );
    final FushiDatabase db = FushiDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final PreferencesRepository prefs = PreferencesRepository(db);
    await prefs.loadFromDb();
    expect(prefs.videoPortraitStripFraction, 0);
    expect(prefs.videoLiveChatWidth, 0);

    // A released handle is read back in the same frame.
    final Future<void> fraction = prefs.setVideoPortraitStripFraction(0.4);
    final Future<void> width = prefs.setVideoLiveChatWidth(312.5);
    expect(prefs.videoPortraitStripFraction, 0.4);
    expect(prefs.videoLiveChatWidth, 312.5);
    await fraction;
    await width;

    final PreferencesRepository reopened = PreferencesRepository(db);
    await reopened.loadFromDb();
    expect(reopened.videoPortraitStripFraction, 0.4);
    expect(reopened.videoLiveChatWidth, 312.5);
    await reopened.setVideoPortraitStripFraction(0);
    await reopened.setVideoLiveChatWidth(0);
    expect(reopened.videoPortraitStripFraction, 0);
    expect(reopened.videoLiveChatWidth, 0);
  });

  group('the player page', () {
    final String page = maskComments(readVideoFushiSource());
    String body(String signature) => compactCode(methodBody(page, signature));

    test('lays out the video and stops the lookup card at the same height', () {
      final String whole = compactCode(page);
      expect(whole, contains('customFraction:_portraitStripFraction'));
      expect(whole, contains('stripFraction:_portraitStripFraction'));
      // With the keyboard up only the layout knows.
      expect(
        whole,
        contains('onVideoBottom:(doublebottom)=>_portraitVideoBottom=bottom'),
      );
      // Only the layout of video and live chat alone has it.
      expect(
        body('double? get _portraitStripFraction'),
        contains('if(!_portraitLiveChatOnlyNow)returnnull;'),
      );
      expect(
        whole,
        contains(
          'stripResize:chatOnly==null?null:_portraitStripResize(chatOnly)',
        ),
      );
    });

    test('keeps the portrait height when the handle is let go', () {
      final String resize = body(
        'VideoPortraitStripResize _portraitStripResize('
        'VideoLiveChatController chat)',
      );
      // While it moves nothing is written.
      expect(
        resize,
        contains(
          'onChanged:(doublefraction)=>'
          '_rebuild(()=>_portraitStripFractionDrag=fraction)',
        ),
      );
      expect(
        resize,
        contains(
          'onEnd:()=>_endPortraitStripDrag('
          'fraction:_portraitStripFractionDrag)',
        ),
      );
      expect(resize, contains('onReset:()=>_endPortraitStripDrag(fraction:0)'));
      expect(
        body('void _endPortraitStripDrag({double? fraction})'),
        contains('appModel.setVideoPortraitStripFraction(fraction)'),
      );
    });

    test('keeps the landscape width when the handle is let go', () {
      final String handle = body('Widget _liveChatResizeHandle({');
      expect(handle, contains('appModel.setVideoLiveChatWidth(keep)'));
      expect(handle, contains('onEnd:()=>end(keep:_liveChatWidthDrag)'));
      expect(handle, contains('onReset:()=>end(keep:0)'));
      // The side panels force the arrow cursor except over a handle (BUG-930).
      expect(handle, contains('_pointerOverSubtitleResizeHandle=hovered'));

      final String panel = body('Widget _liveChatSidePanel(');
      expect(
        panel,
        contains(
          'videoLiveChatPanelWidth(screenWidth:screenWidth,customWidth:'
          '_liveChatWidthDrag??(storedWidth>0?storedWidth:null)',
        ),
      );
      expect(panel, contains('child:_liveChatResizeHandle('));
    });
  });
}
