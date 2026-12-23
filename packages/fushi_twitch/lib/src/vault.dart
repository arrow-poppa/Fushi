part of '../fushi_twitch.dart';

/// One secure record Dart keeps for the native core. Writes are serialised, and
/// one the vault refuses stays pending: a later reply and
/// [TwitchClient.dispose] retry it.
final class _VaultSlot {
  _VaultSlot(this.vault, this._onFailure);

  final TwitchVault vault;
  final void Function() _onFailure;
  Future<void> _tail = Future<void>.value();
  bool _hasPending = false;
  Object? _pending;

  bool get hasPending => _hasPending;

  /// Every write asked for so far has ended.
  Future<void> get settled => _tail;

  /// Stores [record] as JSON; null deletes the entry. Throws `storage` when the
  /// vault refuses, and keeps the write pending.
  Future<void> store(Object? record) {
    _hasPending = true;
    _pending = record;
    final done = _tail.then((_) => _flush());
    _tail = done.catchError((_) {});
    return done;
  }

  /// Tries the pending write again, if there is one.
  Future<void> retry() => _hasPending ? store(_pending) : Future<void>.value();

  Future<void> _flush() async {
    if (!_hasPending) return;
    final value = _pending;
    try {
      await vault.write(value == null ? null : jsonEncode(value));
    } catch (_) {
      _onFailure();
      throw const TwitchException('storage');
    }
    if (identical(value, _pending)) {
      _hasPending = false;
      _pending = null;
    }
  }
}
