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
  /// hangs: every command runs into `REDIS_COMMAND_TIMEOUT`.
  silent,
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
  final Set<Socket> _sockets = {};
  final Map<String, (String, DateTime?)> _data = {};

  /// The commands answered, their names in upper case.
  final List<String> commands = [];

  /// The port, the same after an outage.
  int get port => _port;

  /// What `REDIS_URL` takes: `redis://127.0.0.1:<port>`.
  String get url => 'redis://127.0.0.1:$_port';

  /// The keys held now.
  List<String> get keys => _data.keys.toList().where(_has).toList();

  /// The text at [key], or null.
  String? operator [](String key) {
    final (value, until) = _data[key] ?? (null, null);
    if (until != null && !until.isAfter(DateTime.now())) {
      _data.remove(key);
      return null;
    }
    return value;
  }

  bool _has(String key) => this[key] != null;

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
    } else if (outage != RedisOutage.silent) {
      _dropAll();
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
    for (final socket in _sockets.toList()) {
      socket.destroy();
    }
    _sockets.clear();
  }

  void _accept(Socket socket) {
    if (_outage == RedisOutage.dropped) {
      _refusals++;
      socket.destroy();
      return;
    }
    _sockets.add(socket);
    // A write to a client that went away: its own socket reports it.
    socket.done.ignore();
    var buffer = '';
    void gone([Object? _]) => _sockets.remove(socket);
    socket.listen(
      (data) {
        if (_outage != null) {
          _refusals++;
          return;
        }
        // One character per byte, so that lengths are lengths in bytes.
        buffer += latin1.decode(data);
        for (;;) {
          final parsed = _parse(buffer);
          if (parsed == null) {
            return;
          }
          final (args, end) = parsed;
          buffer = buffer.substring(end);
          final name = args.first.toUpperCase();
          commands.add(name);
          socket.add(latin1.encode(_run(name, args.sublist(1))));
        }
      },
      onDone: gone,
      onError: gone,
    );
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
        return _text(this[key]);
      case ('MGET', _):
        return _list(args.map((key) => _text(this[key])));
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
      case ('EVAL', [final script, '1', final key, ...final values]):
        return _script(script, key, values);
      default:
        return '-ERR TestRedis does not know the command $name\r\n';
    }
  }

  String _set(String key, String value, List<String> options) {
    if (options.contains('NX') && _has(key)) {
      return _text(null);
    }
    _data[key] = (value, null);
    if (options.indexOf('PX') case final at when at >= 0) {
      _expire(key, int.parse(options[at + 1]));
    }
    return _ok;
  }

  String _add(String key, int by) {
    final next = int.parse(this[key] ?? '0') + by;
    _data[key] = ('$next', _data[key]?.$2);
    return _int(next);
  }

  String _expire(String key, int ms) {
    final value = this[key];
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
    return keys.where(regExp.hasMatch);
  }

  /// The three scripts of `RedisStore`, told apart by the commands in them:
  /// a hit in a rate limit's window, and a lock released or extended by its
  /// owner.
  String _script(String script, String key, List<String> args) {
    bool calls(String command) => script.contains("'$command'");
    if (calls('INCR') && calls('PTTL') && !calls('TIME')) {
      final hits = int.parse(this[key] ?? '0');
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
      if (this[key] != args[0]) {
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
