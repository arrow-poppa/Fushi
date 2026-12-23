import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/lookup/latin_word_lookup.dart';
import 'package:fushi/src/media/video/live_chat_lookup.dart';
import 'package:fushi/src/media/video/twitch/twitch_live_chat_controller.dart';
import 'package:fushi_twitch/fushi_twitch.dart';

void main() {
  for (final MapEntry<String, String> sample in const {
    'en': 'walked',
    'fr': 'êtes',
    'de': 'aufgemacht',
    'es': 'hablaron',
    'it': 'parlavano',
    'pt': 'português',
    'ru': 'читали',
    'el': 'γράφεις',
    'NFD': 'cafe\u0301',
    'de-compound': 'Haustürschlüssel',
  }.entries) {
    test('${sample.key} every grapheme anchors at the word after emotes', () {
      const String prefix = '👩🏽‍💻 Kappa 🇵🇹 ';
      final String word = sample.value;
      final String text = '$prefix$word 👨‍👩‍👧‍👦';
      for (int i = 0; i < word.characters.length; i++) {
        final LiveChatLookup hit = LiveChatLookup.at(
          text,
          prefix.characters.length + i,
        )!;
        expect(hit.explicitBoundary, isFalse);
        expect(hit.sentence, text);
        expect(hit.term, '$word 👨‍👩‍👧‍👦');
        expect(hit.utf8Start, utf8.encode(prefix).length);
        expect(hit.utf16Start, prefix.length);
        expect(latinWordRangeAt(text, prefix.length + i)?.start, prefix.length);
      }
    });
  }

  test('Japanese retains the tapped character and the full sentence', () {
    const String text = '🧑‍🚀 Kappa 今日は食べた！';
    final LiveChatLookup hit = LiveChatLookup.at(
      text,
      '🧑‍🚀 Kappa 今日は'.characters.length,
    )!;
    expect(hit.term, '食べた！');
    expect(hit.sentence, text);
  });

  test(
    'dictionary decides whether earlier words and clitics cover the tap',
    () {
      for (final String phrase in [
        "don't",
        'l’esprit',
        "dell'uomo",
        'disse-me',
        'bem‑estar',
        'look forward to',
        'give up',
      ]) {
        final String text = '🙂 $phrase Kappa';
        for (int i = 0; i < phrase.characters.length; i++) {
          if (phrase.characters.elementAt(i) == ' ') continue;
          final LiveChatLookup hit = LiveChatLookup.at(
            text,
            2 + i,
            matchedUnits: (s) => s.startsWith(phrase) ? phrase.length : 0,
          )!;
          expect(hit.term, '$phrase Kappa', reason: '$phrase tap $i');
        }
      }
      expect(
        LiveChatLookup.at('l’esprit', 5, matchedUnits: (_) => 1)!.term,
        'esprit',
      );
      expect(
        LiveChatLookup.at('well-known', 7, matchedUnits: (_) => 4)!.term,
        'known',
      );
    },
  );

  test('explicit phrase has exact UTF-8, UTF-16 and grapheme bounds', () {
    const String prefix = '👨‍👩‍👧‍👦 Kappa ';
    const String phrase = 'look forward to';
    const String text = '$prefix$phrase 🇫🇷';
    final int start = prefix.characters.length;
    final LiveChatLookup hit = LiveChatLookup.at(
      text,
      start,
      end: start + phrase.characters.length,
      matchedUnits: (_) => throw StateError('unexpected probe'),
    )!;
    expect(hit.sentence, text);
    expect(hit.explicitBoundary, isTrue);
    expect(text.substring(hit.utf16Start, hit.utf16End), phrase);
    expect(
      utf8.decode(utf8.encode(text).sublist(hit.utf8Start, hit.utf8End)),
      phrase,
    );
  });

  test('rendered fragments and fallback both preserve the original', () {
    for (final String emote in ['Kappa', 'mismatched']) {
      const String text = '👩🏽‍💻 Kappa 食べた';
      final TwitchChatEntry entry = TwitchChatEntry(
        NormalizedChatMessage.fromJson({
          'id': '1',
          'text': text,
          'fragments': [
            {'type': 'text', 'text': '👩🏽‍💻 '},
            {'type': 'emote', 'name': emote},
            {'type': 'text', 'text': ' 食べた'},
          ],
        }),
        0,
      );
      expect(entry.runs.map((r) => r.text).join(), text);
      expect(entry.runs.any((r) => r.emphasized), emote == 'Kappa');
    }
  });

  test('overflow, delete, clear user and clear all during lookup', () {
    final TwitchChatWindow window = TwitchChatWindow(capacity: 2, maxUnits: 8);
    ChatItem message(String id, String uid) => ChatItem.fromJson({
      'kind': 'message',
      'id': id,
      'userId': uid,
      'text': '🙂',
    });
    void push(List<ChatItem> items, {bool frozen = true}) {
      window.apply(items, frozen: frozen, positionMs: 12);
    }

    push([message('0', 'a'), message('1', 'b')], frozen: false);
    push([message('2', 'c'), message('3', 'a'), message('4', 'b')]);
    expect(window.gap, isTrue);
    expect(window.pendingCount, 2);
    expect(window.messages.map((e) => e.id), ['0', '1']);
    push([
      const ChatDeletionItem(messageId: '0'),
      const ChatClearItem(userId: 'b'),
    ]);
    expect(window.messages, isEmpty);
    window.resume();
    expect(window.messages.single.id, '3');
    // The waiting queue dropped '2', so its follower carries the mark.
    expect(window.messages.single.followsGap, isTrue);
    push([message('5', 'a'), const ChatClearItem()]);
    window.resume();
    expect(window.messages, isEmpty);
  });
}
