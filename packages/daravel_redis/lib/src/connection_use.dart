import 'dart:typed_data';

import 'wire.dart';

/// What a command does to the connection it is sent on, beside having its
/// reply. The connection that all callers of a client share takes none of
/// these: a command of another caller may come right behind.
enum ConnectionUse {
  /// Holds up every command behind it for a time.
  waits,

  /// Changes what the commands behind it do, on this connection only: right
  /// among those of one pipeline, on a connection of their own.
  changesNext;

  /// How the command [args] uses its connection; null when it leaves it as
  /// it was, as nearly all do.
  static ConnectionUse? of(RedisArgs args) {
    if (args.isEmpty) {
      return null;
    }
    final name = args.text(0);
    if (name.isEmpty || name.length >= _lengths || !_isLikely(name)) {
      return null;
    }
    return switch (_uses[name.toUpperCase()]) {
      waits when args.blocks == null => null,
      final use => use,
    };
  }

  static const Map<String, ConnectionUse> _uses = {
    'BLPOP': waits,
    'BRPOP': waits,
    'BRPOPLPUSH': waits,
    'BLMOVE': waits,
    'BZPOPMIN': waits,
    'BZPOPMAX': waits,
    'BLMPOP': waits,
    'BZMPOP': waits,
    'WAIT': waits,
    'WAITAOF': waits,
    'XREAD': waits,
    'XREADGROUP': waits,
    'MULTI': changesNext,
    'EXEC': changesNext,
    'DISCARD': changesNext,
    'WATCH': changesNext,
    'UNWATCH': changesNext,
    'SELECT': changesNext,
  };

  static const int _lengths = 16;

  /// Whether a name of [_uses] has this length and this first letter. Asked
  /// before every command, where the name in upper case and its hash would
  /// be a cost to all for the sake of a few.
  static bool _isLikely(String name) =>
      _likely[name.length << 5 | name.codeUnitAt(0) & 31] != 0;

  static final Uint8List _likely = () {
    final likely = Uint8List(_lengths << 5);
    for (final name in _uses.keys) {
      likely[name.length << 5 | name.codeUnitAt(0) & 31] = 1;
    }
    return likely;
  }();

  /// Why the command [args], one of [of], is not sent on the shared
  /// connection, and what does it instead.
  static UnsupportedError refusal(RedisArgs args, {required bool cluster}) {
    final name = args.text(0).toUpperCase();
    final instead = switch (name) {
      'SELECT' when cluster => 'A cluster has database 0 only.',
      'SELECT' =>
        'Give a connection its database with REDIS_DB (REDIS_CACHE_DB) or '
            'in its URL, send SELECT and what follows it as one pipeline(), '
            'or open a connection with dedicated().',
      _ when cluster =>
        'Open a connection to the server of the keys with '
            'dedicated(key: ...), or write a script for eval().',
      _ =>
        'Send all of MULTI ... EXEC as one pipeline(), open a connection '
            'with dedicated(), or write a script for eval().',
    };
    return UnsupportedError(
      '$name changes the connection for the commands after it, and all '
      'callers of this client share that one. $instead',
    );
  }
}
