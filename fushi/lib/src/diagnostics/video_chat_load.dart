/// How much work the chat panel did, for the video diagnostics: with these
/// counts beside mpv's figures, one log can tell what drawing the chat costs
/// from what decoding costs. Counts only.
library;

/// The counters the chat writes, one set for the process. All but [panels] only
/// grow, so a replaced chat or a rotated panel never makes an interval come out
/// negative.
abstract final class VideoChatLoad {
  /// Mounted panels. A count, not a flag: a rotation mounts the new panel before
  /// the old one goes. Kept whether or not the diagnostics are on, since they
  /// can be switched on while a panel is up.
  static int panels = 0;

  /// Changes the panels were told about, and rows they built, while the
  /// diagnostics were on.
  static int updates = 0;
  static int rows = 0;

  /// Frames of emotes decoded, counted the same way. An emote on screen many times
  /// is decoded once.
  static int emoteFrames = 0;

  static VideoChatLoadReading read() => VideoChatLoadReading(
    panels: panels,
    updates: updates,
    rows: rows,
    emoteFrames: emoteFrames,
  );
}

/// [VideoChatLoad] at one moment.
final class VideoChatLoadReading {
  const VideoChatLoadReading({
    required this.panels,
    required this.updates,
    required this.rows,
    required this.emoteFrames,
  });

  final int panels;
  final int updates;
  final int rows;
  final int emoteFrames;

  /// The chat's part of the periodic stats line: the panels mounted now, and
  /// what happened since [previous]. A first reading has no interval.
  String describeSince(VideoChatLoadReading? previous) {
    String since(int now, int? before) =>
        before == null ? '-' : '${now - before}';
    return 'chat=$panels '
        'chat-updates=${since(updates, previous?.updates)} '
        'chat-rows=${since(rows, previous?.rows)} '
        'chat-emote-frames=${since(emoteFrames, previous?.emoteFrames)}';
  }
}
