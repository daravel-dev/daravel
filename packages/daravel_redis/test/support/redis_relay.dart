import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_redis/src/resp.dart';

/// Puts the commands of one connection and their answers together from the
/// pieces in which they come.
final class RelayedAnswers {
  final Queue<bool> _sent = Queue(); // Whether each command is a script.
  final List<Object?> _answers = [];
  final BytesBuilder _held = BytesBuilder();
  late final RespDecoder _commands = RespDecoder((command) {
    final name = (command! as List<Object?>).first! as String;
    _sent.add(name.toUpperCase().startsWith('EVAL'));
  });
  late final RespDecoder _replies = RespDecoder(_answers.add);

  /// A piece of what the client sends.
  void sent(List<int> piece) => _commands.add(piece);

  /// A piece of what the server sends: null while an answer is not whole,
  /// then its bytes and whether a script has run. The error of one that the
  /// server does not know yet is no run.
  ({Uint8List bytes, bool hasRun})? answered(List<int> piece) {
    _held.add(piece);
    _replies.add(piece);
    if (_answers.isEmpty) {
      return null;
    }
    var hasRun = false;
    for (final answer in _answers) {
      final isScript = _sent.removeFirst();
      hasRun = hasRun || isScript && answer is! RespError;
    }
    _answers.clear();
    return (bytes: _held.takeBytes(), hasRun: hasRun);
  }
}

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
    final answers = RelayedAnswers();
    client.listen(
      (data) {
        answers.sent(data);
        server.add(data);
      },
      onError: (Object _) {},
      onDone: server.destroy,
    );
    try {
      await for (final data in server) {
        final answer = answers.answered(data);
        if (answer == null) {
          continue;
        }
        longest = max(longest, answer.bytes.length);
        if (answer.hasRun) {
          final run = afterScript;
          afterScript = null;
          await run?.call();
        }
        client.add(answer.bytes);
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
