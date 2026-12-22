import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:fushi/src/lookup/latin_word_lookup.dart';
import 'package:fushi/src/media/video/subtitle_transcript_text.dart';

/// Only produced during a lookup, never on chat receipt. End is exclusive.
/// The complete, immutable source remains the sentence for mining.
@immutable
final class LiveChatLookup {
  const LiveChatLookup._(
    this.sentence,
    this.start,
    this.end,
    this.term, {
    this.explicitBoundary = false,
  });
  final bool explicitBoundary;
  final String sentence, term;
  final int start, end;
  int get utf16Start => sentence.characters.take(start).string.length;
  int get utf16End => utf16Start + term.length;
  int get utf8Start => utf8.encode(sentence.substring(0, utf16Start)).length;
  int get utf8End => utf8Start + utf8.encode(term).length;

  /// A tap keeps the suffix for dictionary longest-match. A drag explicitly
  /// bounds the query without changing the sentence supplied to Anki.
  static LiveChatLookup? at(
    String sentence,
    int index, {
    int? end,
    LookupMatchedUnits? matchedUnits,
    bool includePhrases = true,
  }) {
    final int length = sentence.characters.length;
    if (index < 0 || index >= length) return null;
    if (end != null) {
      if (end <= index || end > length) return null;
      final String query = sentence.characters.getRange(index, end).string;
      if (query.trim().isEmpty) return null;
      return LiveChatLookup._(
        sentence,
        index,
        end,
        query,
        explicitBoundary: true,
      );
    }
    final span = subtitleTranscriptLookupSpan(
      sentence,
      index,
      matchedUnits: matchedUnits,
      includePhrases: includePhrases,
    );
    if (span.start < 0) return null;
    return LiveChatLookup._(sentence, span.start, length, span.term);
  }
}
