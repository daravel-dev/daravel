import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// How a [TestRedis] is gone (`Storm.redisDown`).
enum RedisOutage {
  /// The port refuses connections: the server is not running.
  refused,

  /// Connections are accepted and dropped at once, as by a proxy or a load
  /// balancer whose Redis is gone.
  dropped,

  /// Connections stay open and nothing is answered, as by a server that
  /// hangs: every command runs into `REDIS_COMMAND_TIMEOUT`. What was sent
  /// meanwhile runs once the server is back, as it does there, also for a
  /// client that gave up.
  silent,
}

typedef _Database = Map<String, (String, DateTime?)>;

/// A client: the text it has sent and nobody has read, and its `SELECT`.
final class _Connection {
  _Connection(this.socket);

  final Socket socket;
  String received = '';
  int database = 0;
  bool open = true;
}

/// A small Redis in the test's process, for tests of an application with
/// `withRedis()` that need no server and no Docker:
///
/// ```dart
/// final redis = await TestRedis.start();
/// app = await bootTestApp(createApp, env: {'REDIS_URL': redis.url});
/// ```
///
/// It holds text with an expiry, which is what the cache, its locks,
/// sessions, the JWT denylist and `throttle` in Redis need. Any other
/// command or script (a queue in Redis, `Cache.tags`, a sliding window) is
/// answered with an error that names it: test those on a real server.
final class TestRedis {
  TestRedis._();

  /// A server on a free port of 127.0.0.1, stopped when the test ends (or
  /// the file, when started in `setUpAll`).
  static Future<TestRedis> start() async {
    final redis = TestRedis._();
    await redis._listen();
    addTearDown(redis._close);
    return redis;
  }

  ServerSocket? _server;
  int _port = 0;
  RedisOutage? _outage;
  int _refusals = 0;
  final List<_Connection> _connections = [];
  final Map<int, _Database> _databases = {};

  /// The database of the command that runs.
  _Database _data = {};

  /// The commands answered, their names in upper case.
  final List<String> commands = [];

  /// The port, the same after an outage.
  int get port => _port;

  /// What `REDIS_URL` takes: `redis://127.0.0.1:<port>`.
  String get url => 'redis://127.0.0.1:$_port';

  /// The keys held now, of every database.
  List<String> get keys => [
    for (final data in _databases.values)
      ...data.keys.toList().where((key) => _live(data, key) != null),
  ];

  /// The text at [key], in the first database that has it, or null.
  String? operator [](String key) {
    for (final data in _databases.values) {
      if (_live(data, key) case final value?) {
        return value;
      }
    }
    return null;
  }

  static String? _live(_Database data, String key) {
    final (value, until) = data[key] ?? (null, null);
    if (until != null && !until.isAfter(DateTime.now())) {
      data.remove(key);
      return null;
    }
    return value;
  }

  String? _get(String key) => _live(_data, key);
  bool _has(String key) => _get(key) != null;

  /// The connections and commands that met the current outage. Nobody
  /// counts them at a port that refuses.
  int? get refusals => _outage == RedisOutage.refused ? null : _refusals;

  /// Takes the server away as [outage] says, or brings it back with the
  /// data it had (null). `Storm.redisDown` does both, and never forgets the
  /// second.
  Future<void> setOutage(RedisOutage? outage) async {
    final before = _outage;
    _outage = outage;
    if (outage != null) {
      _refusals = 0;
    }
    if (outage == RedisOutage.refused) {
      await _close();
    } else if (before == RedisOutage.refused) {
      await _listen();
    } else if (outage == RedisOutage.dropped) {
      _dropAll();
    } else if (outage == null) {
      _connections.toList().forEach(_answer);
    }
  }

  Future<void> _listen() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, _port);
    _server = server;
    _port = server.port;
    server.listen(_accept);
  }

  Future<void> _close() async {
    await _server?.close();
    _server = null;
    _dropAll();
  }

  void _dropAll() {
    for (final connection in _connections.toList()) {
      connection.socket.destroy();
    }
    _connections.clear();
  }

  void _accept(Socket socket) {
    if (_outage == RedisOutage.dropped) {
      _refusals++;
      socket.destroy();
      return;
    }
    final connection = _Connection(socket);
    _connections.add(connection);
    // A write to a client that went away: its own socket reports it.
    socket.done.ignore();
    void gone([Object? _]) {
      connection.open = false;
      socket.destroy();
      if (_outage != RedisOutage.silent) {
        _connections.remove(connection);
      }
    }

    socket.listen(
      (data) {
        // One character per byte, so that lengths are lengths in bytes.
        connection.received += latin1.decode(data);
        if (_outage == null) {
          _answer(connection);
        } else {
          _refusals++;
        }
      },
      onDone: gone,
      onError: gone,
    );
  }

  /// Runs the commands [connection] has sent.
  void _answer(_Connection connection) {
    for (;;) {
      final parsed = _parse(connection.received);
      if (parsed == null) {
        break;
      }
      final (args, end) = parsed;
      connection.received = connection.received.substring(end);
      final name = args.first.toUpperCase();
      commands.add(name);
      if (name == 'SELECT') {
        connection.database = int.parse(args[1]);
      }
      _data = _databases[connection.database] ??= {};
      String reply;
      try {
        reply = _run(name, args.sublist(1));
      } on FormatException {
        reply = '-ERR value is not an integer or out of range\r\n';
      }
      if (connection.open) {
        connection.socket.add(latin1.encode(reply));
      }
    }
    if (!connection.open) {
      _connections.remove(connection);
    }
  }

  /// One command (`*2\r\n$3\r\nGET\r\n...`) and where it ends, or null
  /// while it is not complete.
  static (List<String>, int)? _parse(String text) {
    final head = text.indexOf('\r\n');
    if (head < 0) {
      return null;
    }
    final args = <String>[];
    var at = head + 2;
    for (var left = int.parse(text.substring(1, head)); left > 0; left--) {
      final start = text.indexOf('\r\n', at) + 2;
      if (start < 2) {
        return null;
      }
      final end = start + int.parse(text.substring(at + 1, start - 2));
      if (text.length < end + 2) {
        return null;
      }
      args.add(text.substring(start, end));
      at = end + 2;
    }
    return (args, at);
  }

  static const String _ok = '+OK\r\n';
  static String _int(int value) => ':$value\r\n';
  static String _text(String? value) =>
      value == null ? '\$-1\r\n' : '\$${value.length}\r\n$value\r\n';
  static String _list(Iterable<String> replies) =>
      '*${replies.length}\r\n${replies.join()}';

  String _run(String name, List<String> args) {
    switch ((name, args)) {
      case ('PING', _):
        return '+PONG\r\n';
      case ('SELECT' || 'AUTH', _):
        return _ok;
      case ('GET', [final key]):
        return _text(_get(key));
      case ('MGET', _):
        return _list(args.map((key) => _text(_get(key))));
      case ('EXISTS', _):
        return _int(args.where(_has).length);
      case ('SET', [final key, final value, ...final options]):
        return _set(key, value, [for (final o in options) o.toUpperCase()]);
      case ('DEL' || 'UNLINK', _):
        final held = args.where(_has).toList();
        held.forEach(_data.remove);
        return _int(held.length);
      case ('INCRBY', [final key, final by]):
        return _add(key, int.parse(by));
      case ('DECRBY', [final key, final by]):
        return _add(key, -int.parse(by));
      case ('PEXPIRE', [final key, final ms]):
        return _expire(key, int.parse(ms));
      case ('PTTL', [final key]):
        return _int(_left(key));
      case ('SCAN', [_, 'MATCH', final pattern, ...]):
        return _list([_text('0'), _list(_matching(pattern).map(_text))]);
      case ('EVALSHA', _):
        return '-NOSCRIPT No matching script.\r\n';
      case ('EVAL', [final script, final count, ...final rest])
          when script.contains("'UNLINK'"):
        final keys = int.parse(count);
        return _sweep(rest.sublist(0, keys), rest[keys] == 'locks');
      case ('EVAL', [final script, '1', final key, ...final values]):
        return _script(script, key, values);
      default:
        return '-ERR TestRedis does not know the command $name\r\n';
    }
  }

  String _set(String key, String value, List<String> options) {
    if (options.contains(_has(key) ? 'NX' : 'XX')) {
      return _text(null);
    }
    _data[key] = (value, null);
    if (options.indexOf('PX') case final at when at >= 0) {
      _expire(key, int.parse(options[at + 1]));
    }
    return _ok;
  }

  String _add(String key, int by) {
    final next = int.parse(_get(key) ?? '0') + by;
    _data[key] = ('$next', _data[key]?.$2);
    return _int(next);
  }

  String _expire(String key, int ms) {
    final value = _get(key);
    if (value == null) {
      return _int(0);
    }
    _data[key] = (value, DateTime.now().add(Duration(milliseconds: ms)));
    return _int(1);
  }

  int _left(String key) => !_has(key)
      ? -2
      : _data[key]!.$2?.difference(DateTime.now()).inMilliseconds ?? -1;

  Iterable<String> _matching(String pattern) {
    // MATCH with `*` only; `\` keeps the character after it as it is.
    final regExp = RegExp(
      '^${pattern.replaceAllMapped(RegExp(r'\\(.)|(\*)|([^\\*]+)', dotAll: true), (m) => m[2] != null ? '.*' : RegExp.escape(m[1] ?? m[3]!))}\$',
      dotAll: true,
    );
    return _data.keys.toList().where(_has).where(regExp.hasMatch);
  }

  /// The script of `RedisStore` that deletes the locks among [keys], or
  /// the values: a lock's text is neither JSON nor PHP's `serialize()`.
  String _sweep(List<String> keys, bool locks) {
    bool isLock(String text) =>
        text != 'N;' &&
        !text.startsWith(RegExp('[bidsaOCE]:')) &&
        !_numeric.hasMatch(text) &&
        !_isJson(text);
    final gone = [
      for (final key in keys)
        if (_get(key) case final text? when isLock(text) == locks) key,
    ];
    gone.forEach(_data.remove);
    return _int(gone.length);
  }

  static final RegExp _numeric = RegExp(
    r'^\s*[+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\s*$',
  );

  static bool _isJson(String text) {
    try {
      jsonDecode(text);
      return true;
    } on FormatException {
      return false;
    }
  }

  /// The other scripts of `RedisStore`, told apart by the commands in them:
  /// a hit in a rate limit's window, and a lock released or extended by its
  /// owner.
  String _script(String script, String key, List<String> args) {
    bool calls(String command) => script.contains("'$command'");
    if (calls('INCR') && calls('PTTL') && !calls('TIME')) {
      final hits = int.parse(_get(key) ?? '0');
      if (hits >= int.parse(args[0])) {
        return _list([_int(0), _int(hits), _int(_left(key))]);
      }
      _add(key, 1);
      if (hits == 0) {
        _expire(key, int.parse(args[1]));
      }
      return _list([_int(1), _int(hits + 1), _int(_left(key))]);
    }
    if (script.contains("redis.call('GET', KEYS[1]) == ARGV[1]")) {
      if (_get(key) != args[0]) {
        return _int(0);
      }
      if (calls('PEXPIRE')) {
        return _expire(key, int.parse(args[1]));
      }
      _data.remove(key);
      return _int(1);
    }
    return '-ERR TestRedis does not know this script\r\n';
  }
}
