import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'no_delay.dart';

/// What a [FakeRedis] does with its clients.
enum FakeRedisMode {
  /// Answers.
  up,

  /// Accepts a connection and drops it at once, as a proxy whose backend is
  /// gone does.
  dropping,

  /// Accepts connections and answers nothing.
  silent,
}

/// A Redis small enough to take away in the middle of a test: strings with
/// expiry, `SET NX` locks and their release script, tag lists that hold
/// nothing. [mode] decides what clients meet; [stop] refuses the port, and
/// [start] brings the server back on it with the data it had.
final class FakeRedis {
  FakeRedis._();

  /// A server on a free port of 127.0.0.1.
  static Future<FakeRedis> listen() async {
    final server = FakeRedis._();
    await server.start();
    return server;
  }

  ServerSocket? _server;
  int _port = 0;
  final Set<Socket> _sockets = {};
  final Map<String, (String, DateTime?)> _data = {};
  FakeRedisMode _mode = FakeRedisMode.up;

  /// The commands answered, their names in upper case.
  final List<String> commands = [];

  /// How many connections were accepted.
  int connections = 0;

  /// Answers a command in place of the server when it returns a reply
  /// (`-LOADING ...`, without the line end); null leaves it to the server.
  /// [connection] counts from 1, in the order they were accepted.
  String? Function(List<String> args, int connection)? answer;

  /// What [answer] returns for a command that gets its reply later, by
  /// [say].
  static const String later = 'later';

  final Map<int, Socket> _byNumber = {};

  /// Sends [replies] (`+OK`, without the line ends) to [connection] at once,
  /// for commands that [answer] put off.
  void say(int connection, List<String> replies) => _byNumber[connection]!.add(
    latin1.encode([for (final reply in replies) '$reply\r\n'].join()),
  );

  /// The port, the same after [stop] and [start].
  int get port => _port;

  /// `redis://127.0.0.1:<port>`.
  String get url => 'redis://127.0.0.1:$_port';

  /// The keys held, for assertions.
  Iterable<String> get keys => _data.keys;

  /// The text at [key], or null.
  String? operator [](String key) => _live(key);

  /// What clients meet from now on; the open connections end when it is
  /// not [FakeRedisMode.up].
  set mode(FakeRedisMode mode) {
    _mode = mode;
    if (mode != FakeRedisMode.up) {
      _destroyAll();
    }
  }

  void _destroyAll() {
    for (final socket in _sockets.toList()) {
      socket.destroy();
    }
    _sockets.clear();
  }

  /// Listens (again).
  Future<void> start() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, _port);
    _server = server;
    _port = server.port;
    server.listen(_accept);
  }

  /// Refuses the port and ends the open connections.
  Future<void> stop() async {
    await _server?.close();
    _server = null;
    _destroyAll();
  }

  void _accept(Socket socket) {
    if (_mode == FakeRedisMode.dropping) {
      socket.destroy();
      return;
    }
    _sockets.add(socket);
    final connection = ++connections;
    _byNumber[connection] = socket;
    // Each reply on its own, as it is said, not held back for the next.
    noDelay(socket);
    // A write to a client that went away: its own socket reports it.
    socket.done.ignore();
    var buffer = '';
    socket.listen(
      (data) {
        if (_mode != FakeRedisMode.up) {
          return;
        }
        buffer += latin1.decode(data);
        while (true) {
          final parsed = _parse(buffer);
          if (parsed == null) {
            return;
          }
          buffer = buffer.substring(parsed.$2);
          commands.add(parsed.$1.first.toUpperCase());
          final own = answer?.call(parsed.$1, connection);
          if (own == later) {
            continue;
          }
          socket.add(latin1.encode(own == null ? _run(parsed.$1) : '$own\r\n'));
        }
      },
      onDone: () => _sockets.remove(socket),
      onError: (Object _) => _sockets.remove(socket),
    );
  }

  /// One command (`*2\r\n$3\r\nGET\r\n...`) and the characters it took.
  static (List<String>, int)? _parse(String text) {
    final head = text.indexOf('\r\n');
    if (head < 0) {
      return null;
    }
    final parts = <String>[];
    var at = head + 2;
    for (var i = int.parse(text.substring(1, head)); i > 0; i--) {
      final end = text.indexOf('\r\n', at);
      if (end < 0) {
        return null;
      }
      final length = int.parse(text.substring(at + 1, end));
      if (text.length < end + 2 + length + 2) {
        return null;
      }
      parts.add(text.substring(end + 2, end + 2 + length));
      at = end + 2 + length + 2;
    }
    return (parts, at);
  }

  String? _live(String key) {
    final entry = _data[key];
    if (entry == null) {
      return null;
    }
    if (entry.$2?.isBefore(DateTime.now()) ?? false) {
      _data.remove(key);
      return null;
    }
    return entry.$1;
  }

  static String _bulk(String? value) =>
      value == null ? '\$-1\r\n' : '\$${value.length}\r\n$value\r\n';

  String _run(List<String> args) {
    switch (args.first.toUpperCase()) {
      case 'PING':
        return '+PONG\r\n';
      case 'SELECT' || 'AUTH':
        return '+OK\r\n';
      case 'GET':
        return _bulk(_live(args[1]));
      case 'MGET':
        return '*${args.length - 1}\r\n'
            '${args.skip(1).map((key) => _bulk(_live(key))).join()}';
      case 'SET':
        final options = [for (final o in args.skip(3)) o.toUpperCase()];
        if (options.contains('NX') && _live(args[1]) != null ||
            options.contains('XX') && _live(args[1]) == null) {
          return _bulk(null);
        }
        final px = options.indexOf('PX');
        _data[args[1]] = (
          args[2],
          px < 0
              ? null
              : DateTime.now().add(
                  Duration(milliseconds: int.parse(options[px + 1])),
                ),
        );
        return '+OK\r\n';
      case 'DEL' || 'UNLINK':
        final found = args.skip(1).where((key) => _live(key) != null).toList();
        found.forEach(_data.remove);
        return ':${found.length}\r\n';
      case 'PEXPIRE':
        final held = _live(args[1]);
        if (held == null) {
          return ':0\r\n';
        }
        _data[args[1]] = (
          held,
          DateTime.now().add(Duration(milliseconds: int.parse(args[2]))),
        );
        return ':1\r\n';
      case 'PTTL':
        final until = _live(args[1]) == null ? null : _data[args[1]]!.$2;
        return until == null
            ? ':-1\r\n'
            : ':${until.difference(DateTime.now()).inMilliseconds}\r\n';
      case 'ZADD' || 'ZREM':
        return ':1\r\n';
      case 'EVALSHA':
        return '-NOSCRIPT No matching script.\r\n';
      case 'EVAL' when args[1].contains('ZADD'):
        return _bulk(null); // A tag's list, written again.
      case 'EVAL' when args[1].contains('DEL'):
        // The lock's release: only for its owner.
        if (_live(args[3]) != args[4]) {
          return ':0\r\n';
        }
        _data.remove(args[3]);
        return ':1\r\n';
      default:
        return '-ERR unknown command ${args.first}\r\n';
    }
  }
}
