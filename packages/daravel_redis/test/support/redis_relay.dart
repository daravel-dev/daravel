import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// Stands between a client and a Redis server and passes everything on, for
/// a client that has one command under way at a time.
final class RedisRelay {
  RedisRelay._(this._listening, this._target);

  static Future<RedisRelay> to(Uri target) async {
    final relay = RedisRelay._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      target,
    );
    relay._listening.listen(relay._pass);
    return relay;
  }

  final ServerSocket _listening;
  final Uri _target;
  final List<Socket> _open = [];

  /// The bytes of the longest answer.
  int longest = 0;

  /// Runs once, when the next script has run and before its answer goes on:
  /// between two rounds of a caller that waits for each.
  Future<void> Function()? afterScript;

  Uri get url =>
      _target.replace(host: _listening.address.address, port: _listening.port);

  Future<void> _pass(Socket client) async {
    final server = await Socket.connect(_target.host, _target.port);
    _open.addAll([client, server]);
    unawaited(client.done.then((_) {}, onError: (Object _) {}));
    unawaited(server.done.then((_) {}, onError: (Object _) {}));
    var isScript = false;
    var answered = 0;
    client.listen(
      (data) {
        final head = latin1.decode(data.sublist(0, min(data.length, 40)));
        isScript = head.contains('EVAL');
        answered = 0;
        server.add(data);
      },
      onError: (Object _) {},
      onDone: server.destroy,
    );
    try {
      await for (final data in server) {
        answered += data.length;
        longest = max(longest, answered);
        // Not the error of a script that the server does not know yet.
        if (isScript && data.first != 0x2d) {
          final run = afterScript;
          afterScript = null;
          await run?.call();
        }
        client.add(data);
      }
    } on SocketException {
      // The test has ended.
    }
    client.destroy();
  }

  Future<void> close() async {
    await _listening.close();
    for (final socket in _open) {
      socket.destroy();
    }
  }
}
