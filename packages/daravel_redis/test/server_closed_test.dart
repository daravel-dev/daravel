import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// A server that answers every command `+PONG`, and tells when the client
/// closes its side of each connection.
final class _PongServer {
  _PongServer._(this._server) {
    _server.listen((socket) {
      sockets.add(socket);
      final done = Completer<void>();
      clientClosed.add(done);
      socket.listen(
        (_) => socket.add(utf8.encode('+PONG\r\n')),
        onError: (Object _) {},
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
      );
    });
  }

  static Future<_PongServer> start() async =>
      _PongServer._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _server;
  final List<Socket> sockets = [];
  final List<Completer<void>> clientClosed = [];

  int get port => _server.port;

  Future<void> close() async {
    for (final socket in sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

void main() {
  test('a connection the server closed is closed on this side too, and the '
      'next command opens a new one (#622)', () async {
    final server = await _PongServer.start();
    final client = RedisClient(
      RedisConnectionConfig.fromUrl('redis://127.0.0.1:${server.port}'),
    );
    addTearDown(() async {
      await client.close();
      await server.close();
    });
    expect(await client.command(['PING']), 'PONG');
    // The server goes away (a restart, a proxy's idle timeout).
    await server.sockets.single.close();
    // Left half open, this side kept the process alive after shutdown.
    await server.clientClosed.single.future.timeout(const Duration(seconds: 2));
    expect(await client.command(['PING']), 'PONG');
    expect(server.sockets, hasLength(2));
  });
}
