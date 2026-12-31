import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_redis/src/resp.dart';

/// Stands between a client and a Redis server and passes everything on, for
/// a client that has one command under way at a time. An answer goes on once
/// it is whole.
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
    final sent = Queue<bool>(); // Whether each command is a script.
    final commands = RespDecoder((command) {
      final name = (command! as List<Object?>).first! as String;
      sent.add(name.toUpperCase().startsWith('EVAL'));
    });
    client.listen(
      (data) {
        commands.add(data);
        server.add(data);
      },
      onError: (Object _) {},
      onDone: server.destroy,
    );
    final answers = <Object?>[];
    final replies = RespDecoder(answers.add);
    final held = BytesBuilder();
    try {
      await for (final data in server) {
        held.add(data);
        replies.add(data);
        if (answers.isEmpty) {
          continue;
        }
        longest = max(longest, held.length);
        for (final answer in answers) {
          // Not the error of a script that the server does not know yet.
          if (sent.removeFirst() && answer is! RespError) {
            final run = afterScript;
            afterScript = null;
            await run?.call();
          }
        }
        answers.clear();
        client.add(held.takeBytes());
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
