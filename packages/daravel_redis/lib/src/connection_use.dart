import 'dart:typed_data';

import 'wire.dart';

/// What a command does to the connection it is sent on, beside having its
/// reply. The connection that all callers of a client share takes none of
/// these: a command of another caller may come right behind.
enum ConnectionUse {
  /// Holds up every command behind it for a time.
  waits,

  /// Asks who has the writes of its own connection: a true answer right behind
  /// them in one pipeline, and one about nothing on any other connection.
  asksBack,

  /// Changes what the commands behind it do, on this connection only: right
  /// among those of one pipeline, on a connection of their own.
  changesNext,

  /// Ends that each command has one reply, or changes who is logged in, how
  /// replies are written, or whether there is a connection at all: right on
  /// no connection that this client reads for its callers.
  takesOver;

  /// How the command [args] uses its connection; null when it leaves it as
  /// it was, as nearly all do.
  static ConnectionUse? of(RedisArgs args) {
    if (args.isEmpty) {
      return null;
    }
    final first = args[0];
    final name = first is String ? first : args.text(0);
    final length = name.length;
    if (length < _shortest ||
        length > _longest ||
        _likely[length << 5 | name.codeUnitAt(0) & 31] == 0) {
      return null;
    }
    final upper = name.toUpperCase();
    final harmless = switch (upper) {
      'CLIENT' => args.length < 2 || args.text(1).toUpperCase() != 'REPLY',
      'HELLO' => args.length < 2, // It only asks about the server.
      _ => false,
    };
    return switch (_uses[upper]) {
      _ when harmless => null,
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
    'WAIT': asksBack,
    'WAITAOF': asksBack,
    'XREAD': waits,
    'XREADGROUP': waits,
    'MULTI': changesNext,
    'EXEC': changesNext,
    'DISCARD': changesNext,
    'WATCH': changesNext,
    'UNWATCH': changesNext,
    'SELECT': changesNext,
    'SUBSCRIBE': takesOver,
    'PSUBSCRIBE': takesOver,
    'SSUBSCRIBE': takesOver,
    'UNSUBSCRIBE': takesOver,
    'PUNSUBSCRIBE': takesOver,
    'SUNSUBSCRIBE': takesOver,
    'MONITOR': takesOver,
    'SYNC': takesOver,
    'PSYNC': takesOver,
    'CLIENT': takesOver,
    'HELLO': takesOver,
    'AUTH': takesOver,
    'RESET': takesOver,
    'QUIT': takesOver,
  };

  static const int _shortest = 4; // Not GET, SET, DEL or TTL.
  static const int _longest = 12;

  /// Which lengths and first letters the names of [_uses] have. Asked before
  /// every command, where the name in upper case and its hash would be a cost
  /// to all for the sake of a few.
  static final Uint8List _likely = () {
    final likely = Uint8List((_longest + 1) << 5);
    for (final name in _uses.keys) {
      likely[name.length << 5 | name.codeUnitAt(0) & 31] = 1;
    }
    return likely;
  }();

  /// Why the command [args], one of [of], is not sent on the shared
  /// connection, and what does it instead.
  static UnsupportedError refusal(RedisArgs args, {required bool cluster}) {
    final name = args.text(0).toUpperCase();
    final own = cluster ? 'dedicated(key: ...)' : 'dedicated()';
    if (name == 'WAIT' || name == 'WAITAOF') {
      return UnsupportedError(
        '$name asks about the writes of the connection it is sent on, and '
        'would have none of them there. '
        '${cluster ? '' : 'Send it behind the write in one pipeline(), or '}'
        '${cluster ? 'Open' : 'open'} a connection with $own and send both on it.',
      );
    }
    final instead = switch (name) {
      'SELECT' when cluster => 'A cluster has database 0 only.',
      'SELECT' =>
        'Give a connection its database with REDIS_DB (REDIS_CACHE_DB) or '
            'in its URL, send SELECT and what follows it as one pipeline(), '
            'or open a connection with $own.',
      'MULTI' || 'EXEC' || 'DISCARD' || 'WATCH' || 'UNWATCH' =>
        '${cluster ? '' : 'Send all of MULTI ... EXEC as one pipeline(), '}'
            'open a connection with $own, or write a script for eval().',
      'SUBSCRIBE' => 'Use subscribe().',
      'PSUBSCRIBE' => 'Use subscribe() with pattern: true.',
      'SSUBSCRIBE' => 'Use subscribe() with sharded: true.',
      'UNSUBSCRIBE' ||
      'PUNSUBSCRIBE' ||
      'SUNSUBSCRIBE' => 'Use cancel() of what subscribe() gave.',
      'MONITOR' || 'SYNC' || 'PSYNC' => 'Use redis-cli for it.',
      'AUTH' =>
        'Give the connection its user with REDIS_USERNAME and '
            'REDIS_PASSWORD or in its URL.',
      'QUIT' => 'Use close() of the client.',
      _ => 'Open a connection with $own.',
    };
    return UnsupportedError(
      '${name == 'CLIENT' ? 'CLIENT REPLY' : name} changes the connection for the commands after it, and all '
      'callers of this client share that one. '
      '${instead[0].toUpperCase()}${instead.substring(1)}',
    );
  }
}
