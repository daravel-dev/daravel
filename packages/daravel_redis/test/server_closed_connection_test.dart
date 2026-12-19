import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// A server that answers every `PING` with `PONG`, and whose end of each
/// connection says when the client has closed its own (#622).
final class _PingServer {
  _PingServer._(this._server) {
    _server.listen((socket) {
      final ended = Completer<void>();
      sockets.add((socket, ended.future));
      socket.listen(
        (data) {
          final pings = 'PING'.allMatches(latin1.decode(data)).length;
          for (var i = 0; i < pings; i++) {
            socket.add(latin1.encode('+PONG\r\n'));
          }
        },
        onDone: () {
          if (!ended.isCompleted) {
            ended.complete();
          }
          socket.destroy();
        },
        onError: (Object _) {
          if (!ended.isCompleted) {
            ended.complete();
          }
        },
      );
    });
  }

  static Future<_PingServer> start() async =>
      _PingServer._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _server;

  /// Each connection accepted, with when the client closed it.
  final List<(Socket, Future<void>)> sockets = [];

  int get port => _server.port;

  Future<void> close() async {
    for (final (socket, _) in sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

void main() {
  test('a connection the server closed is closed on this side too, before and '
      'after the client reconnects', () async {
    final server = await _PingServer.start();
    addTearDown(server.close);
    final client = RedisClient(RedisConnectionConfig(port: server.port));
    addTearDown(client.close);

    expect(await client.command(['PING']), 'PONG');
    expect(server.sockets, hasLength(1));
    final (first, firstEnded) = server.sockets.single;

    // The server ends the connection (a restart, an idle timeout): the
    // client must close its side, or the socket keeps the process alive.
    await first.close();
    await firstEnded.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('the client kept its side of the connection'),
    );

    expect(await client.command(['PING']), 'PONG');
    expect(server.sockets, hasLength(2), reason: 'a new connection');

    await client.close();
    await server.sockets.last.$2.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('close() left the new connection open'),
    );
  });
}
